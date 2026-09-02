// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Setup} from "../Setup.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_OPENING_MARGIN} from "../../../src/libraries/Constants.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import "../../../src/libraries/Structs.sol";

abstract contract PerpHandler is Setup {
    uint256 internal beaconNonce;

    int24 internal constant DEFAULT_TICK_LOWER = 36870;
    int24 internal constant DEFAULT_TICK_UPPER = 40950;

    uint256 private constant INT256_MIN_ABS =
        57896044618658097711785492504343953926634992332820282019728792003956564819968;
    uint256 private constant UINT256_MAX =
        115792089237316195423570985008687907853269984665640564039457584007913129639935;

    function openMaker(uint256 actorSeed, uint128 marginRaw, uint128 liquidityRaw) external {
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;

        uint128 margin = uint128(_hbound(uint256(marginRaw), 200e6, 50_000e6));
        uint128 liquidity = uint128(_hbound(uint256(liquidityRaw), 1e7, 5e8));

        _fundUsdc(actor, uint256(margin));
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        try perp.openMaker(
            OpenMakerParams({
                holder: actor,
                margin: margin,
                tickLower: DEFAULT_TICK_LOWER,
                tickUpper: DEFAULT_TICK_UPPER,
                liquidity: liquidity,
                maxAmt0In: type(uint128).max,
                maxAmt1In: type(uint128).max,
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 posId
        ) {
            store.addPosition(posId);
            store.setExpectedOwner(posId, actor);
            store.recordUsdcIn(margin);
            store.bumpOpen();
        } catch {}
        hevm.stopPrank();
    }

    function openTaker(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw) external {
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;

        uint128 margin = uint128(_hbound(uint256(marginRaw), MIN_OPENING_MARGIN * 2, 100e6));
        int256 perpDelta = _hboundInt(perpDeltaRaw, -0.3e6, 0.3e6);
        if (perpDelta == 0) perpDelta = 1;

        _fundUsdc(actor, uint256(margin));
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        try perp.openTaker(
            OpenTakerParams({
                holder: actor,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? type(uint128).max : 1,
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 posId
        ) {
            store.addPosition(posId);
            store.setExpectedOwner(posId, actor);
            store.recordUsdcIn(margin);
            store.bumpOpen();
        } catch {}
        hevm.stopPrank();
    }

    function donate(uint128 amountRaw) external {
        uint128 amount = uint128(_hbound(uint256(amountRaw), 0, 1_000e6));
        if (amount == 0) return;
        address actor = actors.pick(0);
        if (actor == address(0)) return;
        _fundUsdc(actor, amount);
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        try perp.donate(amount) {
            store.recordUsdcIn(amount);
        } catch {}
        hevm.stopPrank();
    }

    function advanceTime(uint256 secondsRaw) external {
        uint256 dt = _hbound(secondsRaw, 1, 1 days);
        hevm.warp(block.timestamp + dt);
    }

    function touch() external {
        try perp.touch() {} catch {}
    }

    /// @dev Signs and submits a bounded beacon move so positions can actually drift into liquidatable and
    /// backstoppable territory during a run.
    function moveIndex(uint256 indexSeed) external {
        uint256 newIndex = _hbound(indexSeed, INITIAL_INDEX / 2, INITIAL_INDEX * 2);
        uint256[] memory measurement = new uint256[](1);
        measurement[0] = newIndex;
        uint256 nonce = ++beaconNonce;
        bytes32 digest = verifier.digest(measurement, nonce);
        (uint8 v, bytes32 r, bytes32 sig_s) = hevm.sign(OWNER_PK, digest);
        try beacon.update(abi.encodePacked(r, sig_s, v), abi.encode(measurement, nonce)) {}
        catch {
            return;
        }
        try perp.touch() {} catch {}
    }

    function adjustMargin(uint256 posSeed, uint128 amountRaw) external {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address posOwner = store.expectedOwner(posId);
        uint128 amount = uint128(_hbound(uint256(amountRaw), 1e6, 50e6));

        _fundUsdc(posOwner, amount);
        hevm.startPrank(posOwner);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        if (perp.makerDetails(posId).liquidity != 0) {
            try perp.adjustMaker(
                AdjustMakerParams({
                    posId: posId,
                    marginDelta: int128(amount),
                    liquidityDelta: 0,
                    amt0Limit: 0,
                    amt1Limit: 0,
                    deadline: EXPIRE_AFTER
                })
            ) {
                store.recordUsdcIn(amount);
            } catch {}
        } else {
            try perp.adjustTaker(
                AdjustTakerParams({
                    posId: posId,
                    marginDelta: int128(amount),
                    perpDelta: 0,
                    amt1Limit: 0,
                    reduceOnly: false,
                    deadline: EXPIRE_AFTER
                })
            ) {
                store.recordUsdcIn(amount);
            } catch {}
        }
        hevm.stopPrank();
    }

    function closePosition(uint256 posSeed) external {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address posOwner = store.expectedOwner(posId);

        hevm.startPrank(posOwner);
        uint128 liquidity = perp.makerDetails(posId).liquidity;
        if (liquidity != 0) {
            try perp.adjustMaker(
                AdjustMakerParams({
                    posId: posId,
                    marginDelta: 0,
                    liquidityDelta: -int128(liquidity),
                    amt0Limit: 0,
                    amt1Limit: 0,
                    deadline: EXPIRE_AFTER
                })
            ) {
                _syncAfterExit(posId);
                store.bumpClose();
            } catch {}
        } else {
            int256 closeDelta = -perp.positions(posId).delta.amount0();
            try perp.adjustTaker(
                AdjustTakerParams({
                    posId: posId,
                    marginDelta: 0,
                    perpDelta: closeDelta,
                    amt1Limit: closeDelta > 0 ? type(uint128).max : 1,
                    reduceOnly: true,
                    deadline: EXPIRE_AFTER
                })
            ) {
                _syncAfterExit(posId);
                store.bumpClose();
            } catch {}
        }
        hevm.stopPrank();
    }

    function liquidatePosition(uint256 posSeed) external {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address feeRecipient = actors.pick(posSeed);
        if (feeRecipient == address(0)) return;

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        if (liquidity != 0) {
            try perp.liquidateMaker(posId, feeRecipient, liquidity) {
                _syncAfterExit(posId);
                store.bumpLiquidate();
            } catch {}
        } else {
            int256 amt0 = perp.positions(posId).delta.amount0();
            uint128 perpAmount = uint128(uint256(amt0 < 0 ? -amt0 : amt0));
            try perp.liquidateTaker(posId, feeRecipient, perpAmount) {
                _syncAfterExit(posId);
                store.bumpLiquidate();
            } catch {}
        }
    }

    function backstopPosition(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) external {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return;
        address recipient = actors.pick(recipientSeed);
        address caller = actors.pick(recipientSeed ^ posSeed);
        if (recipient == address(0) || caller == address(0)) return;
        uint128 marginIn = uint128(_hbound(uint256(marginRaw), 10e6, 500e6));

        _fundUsdc(caller, marginIn);
        hevm.startPrank(caller);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);
        if (perp.makerDetails(posId).liquidity != 0) {
            try perp.backstopMaker(posId, marginIn, recipient, EXPIRE_AFTER) {
                store.setExpectedOwner(posId, recipient);
                store.recordUsdcIn(marginIn);
            } catch {}
        } else {
            try perp.backstopTaker(posId, marginIn, recipient, EXPIRE_AFTER) {
                store.setExpectedOwner(posId, recipient);
                store.recordUsdcIn(marginIn);
            } catch {}
        }
        hevm.stopPrank();
    }

    /// @dev Toggles the guardian release pause against live flows.
    function guardianPauseCycle() external {
        if (controller.releasesPaused()) {
            // Reopening is governed by the market governor; the real schedule/execute flow is covered in the
            // unit suites, so here we exercise the post-execution effect directly.
            hevm.prank(governor);
            try controller.unpauseReleases() {} catch {}
        } else {
            hevm.prank(guardian);
            try controller.pauseReleases() {} catch {}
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

        uint128 newAmount = uint128(_hbound(amountSeed, 0, uint256(currentAmount) - 1));
        hevm.startPrank(guardian);
        try controller.pauseClaim(claimId) {}
        catch {
            hevm.stopPrank();
            return;
        }
        try controller.reduceClaim(claimId, newAmount, bytes32(claimSeed)) {
            store.bumpReduce();
        } catch {}
        hevm.stopPrank();
    }

    /// @dev Tightens the bucket or raises the challenge window (bounded), interleaving guardian restriction
    /// with live payouts and pending claims.
    function guardianTighten(uint256 seed, uint128 capSeed) external {
        hevm.startPrank(guardian);
        if (seed % 3 == 0) {
            uint48 window = controller.challengeWindow();
            if (window < 4 hours) try controller.increaseChallengeWindow(window + 1 hours) {} catch {}
        } else {
            (uint128 capacity,,,) = controller.rateLimit();
            if (capacity > 0) {
                uint128 newCap = uint128(_hbound(uint256(capSeed), 0, uint256(capacity) - 1));
                try controller.lowerRateLimit(newCap, 0) {} catch {}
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
        uint256 newCap = _hbound(capSeed, accounted, tvlCap - 1);
        hevm.prank(guardian);
        try perp.lowerTvlCap(newCap) {} catch {}
    }

    /// @dev Raises the cap through governance, restoring headroom after guardian pinches. The scheduling
    /// delay belongs to the external timelock and is covered in the unit suite; here we call as the timelock.
    function adminRaiseTvlCap(uint256 capSeed) external {
        uint256 tvlCap = perp.tvlCap();
        if (tvlCap > type(uint256).max - 250_000e6) return;
        uint256 newCap = _hbound(capSeed, tvlCap, tvlCap + 250_000e6);
        hevm.prank(governor);
        try perp.setTvlCap(newCap) {} catch {}
    }

    /// @dev Releases a random matured escrow claim; reverts (not ready, paused, completed) are expected.
    function releaseClaim(uint256 claimSeed) external {
        uint256 next = controller.nextClaimId();
        if (next <= 1) return;
        uint256 claimId = 1 + (claimSeed % (next - 1));
        try controller.release(claimId) {
            store.bumpRelease();
        } catch {}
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

    function _hbound(uint256 x, uint256 min, uint256 max) internal pure returns (uint256 result) {
        require(min <= max, "PerpHandler _hbound: max is less than min");
        if (x >= min && x <= max) return x;

        uint256 size = max - min + 1;

        if (x <= 3 && size > x) return min + x;
        if (x >= UINT256_MAX - 3 && size > UINT256_MAX - x) return max - (UINT256_MAX - x);

        if (x > max) {
            uint256 diff = x - max;
            uint256 rem = diff % size;
            if (rem == 0) return max;
            result = min + rem - 1;
        } else if (x < min) {
            uint256 diff = min - x;
            uint256 rem = diff % size;
            if (rem == 0) return min;
            result = max - rem + 1;
        }
    }

    function _hboundInt(int256 x, int256 min, int256 max) internal pure returns (int256 result) {
        require(min <= max, "PerpHandler _hboundInt: max is less than min");

        uint256 _x = x < 0 ? (INT256_MIN_ABS - ~uint256(x) - 1) : (uint256(x) + INT256_MIN_ABS);
        uint256 _min = min < 0 ? (INT256_MIN_ABS - ~uint256(min) - 1) : (uint256(min) + INT256_MIN_ABS);
        uint256 _max = max < 0 ? (INT256_MIN_ABS - ~uint256(max) - 1) : (uint256(max) + INT256_MIN_ABS);

        uint256 y = _hbound(_x, _min, _max);

        result = y < INT256_MIN_ABS ? int256(~(INT256_MIN_ABS - y) + 1) : int256(y - INT256_MIN_ABS);
    }
}
