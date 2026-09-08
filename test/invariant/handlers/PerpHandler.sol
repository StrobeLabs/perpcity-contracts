// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {StdUtils} from "forge-std/StdUtils.sol";
import {Setup} from "../Setup.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_OPENING_MARGIN, E6} from "../../../src/libraries/Constants.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import "../../../src/libraries/Structs.sol";

/// @dev Uses StdUtils._bound, not bound(). bound(int256) logs via vm.toString, which Echidna's hevm does not implement.
abstract contract PerpHandler is Setup, StdUtils {
    uint256 internal beaconNonce;

    int24 internal constant DEFAULT_TICK_LOWER = 36870;
    int24 internal constant DEFAULT_TICK_UPPER = 40950;

    /// @dev Range menu keyed on rangeSeed so the physical-capacity reconciliation sees straddling,
    /// one-sided, shared-tick, and wide ranges instead of a single shape. All ticks are
    /// TICK_SPACING-aligned and inside the allowed band around the genesis price (~tick 39120).
    function _pickRange(uint256 rangeSeed) internal pure returns (int24 tickLower, int24 tickUpper) {
        uint256 choice = rangeSeed % 5;
        if (choice == 0) return (DEFAULT_TICK_LOWER, DEFAULT_TICK_UPPER); // straddle (~$40-$60)
        if (choice == 1) return (38700, 39540); // narrow straddle at the genesis price
        if (choice == 2) return (33000, DEFAULT_TICK_LOWER); // below the genesis band
        if (choice == 3) return (DEFAULT_TICK_UPPER, 44700); // above the genesis band
        return (33000, 44700); // wide straddle
    }

    function openMaker(uint256 actorSeed, uint128 marginRaw, uint128 liquidityRaw, uint256 rangeSeed) external {
        if (!_beaconFresh()) return;
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;

        uint128 margin = uint128(_bound(uint256(marginRaw), 200e6, 50_000e6));
        uint128 liquidity = uint128(_bound(uint256(liquidityRaw), 1e7, 5e8));
        (int24 tickLower, int24 tickUpper) = _pickRange(rangeSeed);
        if (!_hasTvlHeadroom(margin)) return;

        _fundUsdc(actor, uint256(margin));
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        uint256 posId = perp.openMaker(
            OpenMakerParams({
                holder: actor,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: type(uint128).max,
                maxAmt1In: type(uint128).max,
                deadline: _deadline()
            })
        );
        hevm.stopPrank();
        store.addPosition(posId);
        store.setExpectedOwner(posId, actor);
        store.recordUsdcIn(margin);
        store.bumpOpen();
    }

    function openTaker(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw) external {
        if (!_beaconFresh()) return;
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;

        uint128 margin = uint128(_bound(uint256(marginRaw), MIN_OPENING_MARGIN * 2, 100e6));
        int256 perpDelta = _bound(perpDeltaRaw, -0.3e6, 0.3e6);
        if (perpDelta == 0) perpDelta = 1;
        if (!_hasTvlHeadroom(margin)) return;
        if (!_hasUtilizationHeadroom(perpDelta)) return;

        _fundUsdc(actor, uint256(margin));
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: actor,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? type(uint128).max : 1,
                deadline: _deadline()
            })
        );
        hevm.stopPrank();
        store.addPosition(posId);
        store.setExpectedOwner(posId, actor);
        store.recordUsdcIn(margin);
        store.bumpOpen();
        store.bumpSwap();
    }

    function donate(uint128 amountRaw) external {
        uint128 amount = uint128(_bound(uint256(amountRaw), 1, 1_000e6));
        if (!_hasTvlHeadroom(amount)) return;
        address actor = actors.pick(0);
        if (actor == address(0)) return;
        _fundUsdc(actor, amount);
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        perp.donate(amount);
        hevm.stopPrank();
        store.recordUsdcIn(amount);
    }

    function advanceTime(uint256 secondsRaw) external {
        uint256 dt = _bound(secondsRaw, 1, 1 days);
        hevm.warp(block.timestamp + dt);
    }

    function touch() external {
        if (!_beaconFresh()) return;
        perp.touch();
    }

    /// @dev Signs and submits a bounded beacon move so positions can actually drift into liquidatable and
    /// backstoppable territory during a run.
    function moveIndex(uint256 indexSeed) external {
        uint256 newIndex = _bound(indexSeed, INITIAL_INDEX / 2, INITIAL_INDEX * 2);
        uint256[] memory measurement = new uint256[](1);
        measurement[0] = newIndex;
        uint256 nonce = ++beaconNonce;
        bytes32 digest = verifier.digest(measurement, nonce);
        (uint8 v, bytes32 r, bytes32 sig_s) = hevm.sign(OWNER_PK, digest);
        beacon.update(abi.encodePacked(r, sig_s, v), abi.encode(measurement, nonce));
        perp.touch();
    }

    function adjustMargin(uint256 posSeed, uint128 amountRaw) external {
        if (!_beaconFresh()) return;
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address posOwner = store.expectedOwner(posId);
        uint128 amount = uint128(_bound(uint256(amountRaw), 1e6, 50e6));
        if (!_hasTvlHeadroom(amount)) return;

        PositionPreview memory pv = perp.previewPosition(posId);
        if (!_meetsRatio(pv.equity + int256(uint256(amount)), pv.value, _liqRatio(posId))) return;

        _fundUsdc(posOwner, amount);
        hevm.startPrank(posOwner);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        if (perp.makerDetails(posId).liquidity != 0) {
            perp.adjustMaker(
                AdjustMakerParams({
                    posId: posId,
                    marginDelta: int128(amount),
                    liquidityDelta: 0,
                    amt0Limit: 0,
                    amt1Limit: 0,
                    deadline: _deadline()
                })
            );
        } else {
            perp.adjustTaker(
                AdjustTakerParams({
                    posId: posId,
                    marginDelta: int128(amount),
                    perpDelta: 0,
                    amt1Limit: 0,
                    reduceOnly: false,
                    deadline: _deadline()
                })
            );
        }
        hevm.stopPrank();
        store.recordUsdcIn(amount);
    }

    function closePosition(uint256 posSeed) external {
        if (!_beaconFresh()) return;
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address posOwner = store.expectedOwner(posId);
        PositionPreview memory pv = perp.previewPosition(posId);
        if (pv.equity < 0) return;

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        if (liquidity != 0 && !_makerRemovalFits(posId)) return;

        hevm.startPrank(posOwner);
        if (liquidity != 0) {
            perp.adjustMaker(
                AdjustMakerParams({
                    posId: posId,
                    marginDelta: 0,
                    liquidityDelta: -int128(liquidity),
                    amt0Limit: 0,
                    amt1Limit: 0,
                    deadline: _deadline()
                })
            );
        } else {
            int256 closeDelta = -perp.positions(posId).delta.amount0();
            perp.adjustTaker(
                AdjustTakerParams({
                    posId: posId,
                    marginDelta: 0,
                    perpDelta: closeDelta,
                    amt1Limit: closeDelta > 0 ? type(uint128).max : 1,
                    reduceOnly: true,
                    deadline: _deadline()
                })
            );
        }
        hevm.stopPrank();
        _syncAfterExit(posId);
        store.bumpClose();
        store.bumpSwap();
    }

    function liquidatePosition(uint256 posSeed) external {
        if (!_beaconFresh()) return;
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address feeRecipient = actors.pick(posSeed);
        if (feeRecipient == address(0)) return;
        if (!perp.previewPosition(posId).liquidatable) return;

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        if (liquidity != 0) {
            if (!_makerRemovalFits(posId)) return;
            perp.liquidateMaker(posId, feeRecipient, liquidity);
        } else {
            int256 amt0 = perp.positions(posId).delta.amount0();
            uint128 perpAmount = uint128(uint256(amt0 < 0 ? -amt0 : amt0));
            if (perpAmount == 0) return;
            perp.liquidateTaker(posId, feeRecipient, perpAmount);
            store.bumpSwap();
        }
        _syncAfterExit(posId);
        store.bumpLiquidate();
    }

    function backstopPosition(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) external {
        if (!_beaconFresh()) return;
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address recipient = actors.pick(recipientSeed);
        address caller = actors.pick(recipientSeed ^ posSeed);
        if (recipient == address(0) || caller == address(0)) return;
        uint128 marginIn = uint128(_bound(uint256(marginRaw), 10e6, 500e6));
        if (!_hasTvlHeadroom(marginIn)) return;

        PositionPreview memory pv = perp.previewPosition(posId);
        if (!pv.backstoppable) return;
        if (!_meetsRatio(pv.equity + int256(uint256(marginIn)), pv.value, _liqRatio(posId))) return;

        _fundUsdc(caller, uint256(marginIn));
        hevm.startPrank(caller);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);
        if (perp.makerDetails(posId).liquidity != 0) perp.backstopMaker(posId, marginIn, recipient, _deadline());
        else perp.backstopTaker(posId, marginIn, recipient, _deadline());
        hevm.stopPrank();
        store.setExpectedOwner(posId, recipient);
        store.recordUsdcIn(marginIn);
    }

    /// @dev Toggles the guardian release pause against live flows.
    function guardianPauseCycle() external {
        if (controller.releasesPaused()) {
            // Reopening is governed by the market governor; the real schedule/execute flow is covered in the
            // unit suites, so here we exercise the post-execution effect directly.
            hevm.prank(governor);
            controller.unpauseReleases();
        } else {
            hevm.prank(guardian);
            controller.pauseReleases();
        }
    }

    /// @dev Pauses and reduces a random pending claim under live flows; the removed amount is paid to the
    /// market owner. The claim stays paused - unpausing is a governor action.
    function guardianReduceClaim(uint256 claimSeed, uint256 amountSeed) external {
        uint256 next = controller.nextClaimId();
        if (next <= 1) return;
        uint256 claimId = 1 + (claimSeed % (next - 1));
        (, uint128 currentAmount,,, ClaimStatus status,) = controller.claims(claimId);
        if (status != ClaimStatus.Pending) return;
        if (currentAmount == 0) return;

        uint128 newAmount = uint128(_bound(amountSeed, 0, uint256(currentAmount) - 1));
        hevm.startPrank(guardian);
        controller.pauseClaim(claimId);
        controller.reduceClaim(claimId, newAmount, bytes32(claimSeed));
        hevm.stopPrank();
        store.bumpReduce();
    }

    /// @dev Tightens the bucket or raises the challenge window (bounded), interleaving guardian restriction
    /// with live payouts and pending claims.
    function guardianTighten(uint256 seed, uint128 capSeed) external {
        hevm.startPrank(guardian);
        if (seed % 3 == 0) {
            uint48 window = controller.challengeWindow();
            if (window < 4 hours) controller.increaseChallengeWindow(window + 1 hours);
        } else {
            (uint128 capacity,,,) = controller.rateLimit();
            if (capacity > 0) {
                uint128 newCap = uint128(_bound(uint256(capSeed), 0, uint256(capacity) - 1));
                controller.lowerRateLimit(newCap, 0);
            }
        }
        hevm.stopPrank();
    }

    /// @dev Pinches the TVL cap down to as little as zero headroom -- never below current accounted TVL --
    /// so ingress paths get exercised against a binding cap without permanently collapsing coverage.
    function guardianLowerTvlCap(uint256 capSeed) external {
        uint256 tvlCap = perp.tvlCap();
        uint256 accounted = perp.accountedTvl();
        if (tvlCap == 0 || accounted > tvlCap - 1) return;
        uint256 newCap = _bound(capSeed, accounted, tvlCap - 1);
        hevm.prank(guardian);
        perp.lowerTvlCap(newCap);
    }

    /// @dev Raises the cap through governance, restoring headroom after guardian pinches. The scheduling
    /// delay belongs to the external timelock and is covered in the unit suite; here we call as the timelock.
    function adminRaiseTvlCap(uint256 capSeed) external {
        uint256 tvlCap = perp.tvlCap();
        if (tvlCap > type(uint256).max - 250_000e6) return;
        uint256 newCap = _bound(capSeed, tvlCap, tvlCap + 250_000e6);
        hevm.prank(governor);
        perp.setTvlCap(newCap);
    }

    /// @dev Partial maker liquidity removal (10%..90%) so the physical ledger's live-price debit and the
    /// stored ledger's prorated add-time debit diverge on makers that stay in the pool; full exits stay in
    /// closePosition.
    function reduceLiquidity(uint256 posSeed, uint256 fractionSeed) external {
        if (!_beaconFresh()) return;
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        uint128 liquidity = perp.makerDetails(posId).liquidity;
        if (liquidity == 0) return;
        uint128 removed = uint128(uint256(liquidity) * (1 + fractionSeed % 9) / 10);
        if (removed == 0) return;
        if (!_makerRemovalFits(posId)) return;
        if (perp.previewPosition(posId).equity < 0) return;

        hevm.prank(store.expectedOwner(posId));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -int128(removed),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: _deadline()
            })
        );
    }

    /// @dev Releases a random matured escrow claim.
    function releaseClaim(uint256 claimSeed) external {
        uint256 next = controller.nextClaimId();
        if (next <= 1) return;
        uint256 claimId = 1 + (claimSeed % (next - 1));
        (,,, uint48 createdAt, ClaimStatus status, bool paused) = controller.claims(claimId);
        if (status != ClaimStatus.Pending) return;
        if (controller.releasesPaused() || paused) return;
        if (block.timestamp < uint256(createdAt) + uint256(controller.challengeWindow())) return;
        controller.release(claimId);
        store.bumpRelease();
    }

    /// @dev A full exit either closes the position outright or (for makers with residual exposure) converts it
    /// to a taker with the same ID and owner. Closure is detected from economic state, NOT from positionOwner,
    /// so the ownership invariants remain a genuine cross-check.
    function _syncAfterExit(uint256 posId) internal {
        if (_isEconomicallyClosed(posId)) store.closePosition(posId);
    }

    function _isEconomicallyClosed(uint256 posId) internal view returns (bool) {
        Position memory pos = perp.positions(posId);
        return pos.margin == 0 && pos.delta.amount0() == 0 && pos.delta.amount1() == 0
            && perp.makerDetails(posId).liquidity == 0;
    }

    function _fundUsdc(address to, uint256 amount) internal {
        uint256 bal = SafeTransferLib.balanceOf(USDC, to);
        if (bal >= amount) return;
        hevm.prank(owner);
        TestnetUSDC(USDC).mint(to, amount - bal);
    }

    function _beaconFresh() internal view returns (bool) {
        (, uint256 updatedAt) = beacon.index();
        return block.timestamp - updatedAt <= LATENCY;
    }

    function _hasTvlHeadroom(uint256 amount) internal view returns (bool) {
        return perp.accountedTvl() + amount <= perp.tvlCap();
    }

    function _hasUtilizationHeadroom(int256 perpDelta) internal view returns (bool) {
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        if (perpDelta > 0) return uint256(oi.long) + uint256(perpDelta) <= cap.long;
        if (perpDelta < 0) return uint256(oi.short) + uint256(-perpDelta) <= cap.short;
        return true;
    }

    function _makerRemovalFits(uint256 posId) internal view returns (bool) {
        Maker memory maker = perp.makerDetails(posId);
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        return cap.long - maker.capacity.long >= oi.long && cap.short - maker.capacity.short >= oi.short;
    }

    /// @dev The live liquidation ratio for the side the position currently sits on. Ratios are no longer
    /// snapshotted onto the Position, so the handler must read the module the same way the gates do.
    function _liqRatio(uint256 posId) internal view returns (uint24 liq) {
        if (perp.makerDetails(posId).liquidity != 0) (, liq,) = marginRatios.makerMarginRatios();
        else (, liq,) = marginRatios.takerMarginRatios();
    }

    function _meetsRatio(int256 equity, uint256 val, uint24 mr) internal pure returns (bool) {
        if (equity <= 0) return false;
        return uint256(equity) * uint256(E6) / (val == 0 ? 1 : val) >= mr;
    }
}
