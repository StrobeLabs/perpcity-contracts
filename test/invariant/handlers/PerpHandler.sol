// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_OPENING_MARGIN} from "../../../src/libraries/Constants.sol";
import {GhostState} from "../ghosts/GhostState.sol";
import {ActorManager} from "./ActorManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {WithdrawalController} from "../../../src/WithdrawalController.sol";
import {ClaimStatus} from "../../../src/libraries/Structs.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import "../../../src/libraries/Structs.sol";
import {Constants} from "../../utils/Constants.sol";

contract PerpHandler is CommonBase, StdCheats, StdUtils, Constants {
    Perp public immutable perp;
    GhostState public immutable ghosts;
    ActorManager public immutable actors;
    IdentityBeacon public immutable beacon;
    ECDSAVerifier public immutable verifier;
    WithdrawalController public immutable controller;
    address public immutable guardian;
    address public immutable governor;
    uint256 public immutable signerPk;
    uint256 public immutable initialIndex;

    uint256 public beaconNonce;

    int24 internal constant DEFAULT_TICK_LOWER = 36870;
    int24 internal constant DEFAULT_TICK_UPPER = 40950;

    constructor(
        Perp _perp,
        GhostState _ghosts,
        ActorManager _actors,
        IdentityBeacon _beacon,
        ECDSAVerifier _verifier,
        uint256 _signerPk,
        uint256 _initialIndex,
        WithdrawalController _controller,
        address _guardian,
        address _governor
    ) {
        perp = _perp;
        ghosts = _ghosts;
        actors = _actors;
        beacon = _beacon;
        verifier = _verifier;
        signerPk = _signerPk;
        initialIndex = _initialIndex;
        controller = _controller;
        guardian = _guardian;
        governor = _governor;
    }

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
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;

        uint128 margin = uint128(bound(uint256(marginRaw), 200e6, 50_000e6));
        uint128 liquidity = uint128(bound(uint256(liquidityRaw), 1e7, 5e8));
        (int24 tickLower, int24 tickUpper) = _pickRange(rangeSeed);

        deal(USDC, actor, uint256(margin));
        vm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        try perp.openMaker(
            OpenMakerParams({
                holder: actor,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: type(uint128).max,
                maxAmt1In: type(uint128).max,
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 posId
        ) {
            ghosts.addPosition(posId);
            ghosts.setExpectedOwner(posId, actor);
            ghosts.recordMarginIn(margin);
            ghosts.bumpOpen();
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    function openTaker(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw) external {
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;

        uint128 margin = uint128(bound(uint256(marginRaw), MIN_OPENING_MARGIN * 2, 100e6));
        int256 perpDelta = bound(perpDeltaRaw, -0.3e6, 0.3e6);
        if (perpDelta == 0) perpDelta = 1;

        deal(USDC, actor, uint256(margin));
        vm.startPrank(actor);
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
            ghosts.addPosition(posId);
            ghosts.setExpectedOwner(posId, actor);
            ghosts.recordMarginIn(margin);
            ghosts.bumpOpen();
            ghosts.bumpSwap();
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    function donate(uint128 amountRaw) external {
        uint128 amount = uint128(bound(uint256(amountRaw), 0, 1_000e6));
        if (amount == 0) return;
        address actor = actors.pick(0);
        if (actor == address(0)) return;
        deal(USDC, actor, amount);
        vm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        try perp.donate(amount) {}
        catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    function advanceTime(uint256 secondsRaw) external {
        uint256 dt = bound(secondsRaw, 1, 1 days);
        vm.warp(block.timestamp + dt);
    }

    function touch() external {
        try perp.touch() {}
        catch {
            ghosts.bumpRevert();
        }
    }

    /// @dev Signs and submits a bounded beacon move so positions can actually drift into liquidatable and
    /// backstoppable territory during a run.
    function moveIndex(uint256 indexSeed) external {
        uint256 newIndex = bound(indexSeed, initialIndex / 2, initialIndex * 2);
        uint256[] memory measurement = new uint256[](1);
        measurement[0] = newIndex;
        uint256 nonce = ++beaconNonce;
        bytes32 digest = verifier.digest(measurement, nonce);
        (uint8 v, bytes32 r, bytes32 sig_s) = vm.sign(signerPk, digest);
        beacon.update(abi.encodePacked(r, sig_s, v), abi.encode(measurement, nonce));
        try perp.touch() {}
        catch {
            ghosts.bumpRevert();
        }
    }

    function adjustMargin(uint256 posSeed, uint128 amountRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok) return;
        address posOwner = ghosts.expectedOwner(posId);
        uint128 amount = uint128(bound(uint256(amountRaw), 1e6, 50e6));

        deal(USDC, posOwner, amount);
        vm.startPrank(posOwner);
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
                ghosts.recordMarginIn(amount);
            } catch {
                ghosts.bumpRevert();
            }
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
                ghosts.recordMarginIn(amount);
            } catch {
                ghosts.bumpRevert();
            }
        }
        vm.stopPrank();
    }

    function closePosition(uint256 posSeed) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok) return;
        address posOwner = ghosts.expectedOwner(posId);

        vm.startPrank(posOwner);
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
                ghosts.bumpClose();
            } catch {
                ghosts.bumpRevert();
            }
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
                ghosts.bumpClose();
                ghosts.bumpSwap();
            } catch {
                ghosts.bumpRevert();
            }
        }
        vm.stopPrank();
    }

    function liquidatePosition(uint256 posSeed) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok) return;
        address feeRecipient = actors.pick(posSeed);
        if (feeRecipient == address(0)) return;

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        if (liquidity != 0) {
            try perp.liquidateMaker(posId, feeRecipient, liquidity) {
                _syncAfterExit(posId);
                ghosts.bumpLiquidate();
            } catch {
                ghosts.bumpRevert();
            }
        } else {
            int256 amt0 = perp.positions(posId).delta.amount0();
            uint128 perpAmount = uint128(uint256(amt0 < 0 ? -amt0 : amt0));
            try perp.liquidateTaker(posId, feeRecipient, perpAmount) {
                _syncAfterExit(posId);
                ghosts.bumpLiquidate();
                ghosts.bumpSwap();
            } catch {
                ghosts.bumpRevert();
            }
        }
    }

    function backstopPosition(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok) return;
        address recipient = actors.pick(recipientSeed);
        address caller = actors.pick(posSeed + 1);
        if (recipient == address(0) || caller == address(0)) return;
        uint128 marginIn = uint128(bound(uint256(marginRaw), 10e6, 500e6));

        deal(USDC, caller, marginIn);
        vm.startPrank(caller);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);
        if (perp.makerDetails(posId).liquidity != 0) {
            try perp.backstopMaker(posId, marginIn, recipient, EXPIRE_AFTER) {
                ghosts.setExpectedOwner(posId, recipient);
            } catch {
                ghosts.bumpRevert();
            }
        } else {
            try perp.backstopTaker(posId, marginIn, recipient, EXPIRE_AFTER) {
                ghosts.setExpectedOwner(posId, recipient);
            } catch {
                ghosts.bumpRevert();
            }
        }
        vm.stopPrank();
    }

    /// @dev Toggles the guardian release pause against live flows.
    function guardianPauseCycle() external {
        if (controller.releasesPaused()) {
            // Reopening is governed by the market governor; the real schedule/execute flow is covered in the
            // unit suites, so here we exercise the post-execution effect directly.
            vm.prank(governor);
            try controller.unpauseReleases() {}
            catch {
                ghosts.bumpRevert();
            }
        } else {
            vm.prank(guardian);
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

        uint128 newAmount = uint128(bound(amountSeed, 0, uint256(currentAmount) - 1));
        vm.startPrank(guardian);
        controller.pauseClaim(claimId);
        try controller.reduceClaim(claimId, newAmount, bytes32(claimSeed)) {
            ghosts.bumpReduce();
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    /// @dev Tightens the bucket or raises the challenge window (bounded), interleaving guardian restriction
    /// with live payouts and pending claims.
    function guardianTighten(uint256 seed, uint128 capSeed) external {
        vm.startPrank(guardian);
        if (seed % 3 == 0) {
            uint48 window = controller.challengeWindow();
            if (window < 4 hours) {
                try controller.increaseChallengeWindow(window + 1 hours) {}
                catch {
                    ghosts.bumpRevert();
                }
            }
        } else {
            (uint128 capacity,,,) = controller.rateLimit();
            if (capacity > 0) {
                uint128 newCap = uint128(bound(uint256(capSeed), 0, uint256(capacity) - 1));
                try controller.lowerRateLimit(newCap, 0) {}
                catch {
                    ghosts.bumpRevert();
                }
            }
        }
        vm.stopPrank();
    }

    /// @dev Pinches the TVL cap down to as little as zero headroom -- never below current accounted TVL --
    /// so ingress paths get exercised against a binding cap without permanently collapsing coverage.
    function guardianLowerTvlCap(uint256 capSeed) external {
        uint256 tvlCap = perp.tvlCap();
        uint256 accounted = perp.accountedTvl();
        if (tvlCap == 0 || accounted > tvlCap - 1) return;
        uint256 newCap = bound(capSeed, accounted, tvlCap - 1);
        vm.prank(guardian);
        perp.lowerTvlCap(newCap);
    }

    /// @dev Raises the cap through governance, restoring headroom after guardian pinches. The scheduling
    /// delay belongs to the external timelock and is covered in the unit suite; here we call as the timelock.
    function adminRaiseTvlCap(uint256 capSeed) external {
        uint256 tvlCap = perp.tvlCap();
        if (tvlCap > type(uint256).max - 250_000e6) return;
        uint256 newCap = bound(capSeed, tvlCap, tvlCap + 250_000e6);
        vm.prank(governor);
        perp.setTvlCap(newCap);
    }

    /// @dev Partial maker liquidity removal (10%..90%) so the physical ledger's live-price debit and the
    /// stored ledger's prorated add-time debit diverge on makers that stay in the pool; full exits stay in
    /// closePosition. Coverage and health rejections are expected.
    function reduceLiquidity(uint256 posSeed, uint256 fractionSeed) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok) return;
        uint128 liquidity = perp.makerDetails(posId).liquidity;
        if (liquidity == 0) return;
        uint128 removed = uint128(uint256(liquidity) * (1 + fractionSeed % 9) / 10);
        if (removed == 0) return;

        vm.startPrank(ghosts.expectedOwner(posId));
        try perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -int128(removed),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        ) {}
        catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    /// @dev Releases a random matured escrow claim; reverts (not ready, paused, completed) are expected.
    function releaseClaim(uint256 claimSeed) external {
        uint256 next = controller.nextClaimId();
        if (next <= 1) return;
        uint256 claimId = 1 + (claimSeed % (next - 1));
        try controller.release(claimId) {
            ghosts.bumpRelease();
        } catch {
            ghosts.bumpRevert();
        }
    }

    /// @dev A full exit either closes the position outright or (for makers with residual exposure) converts it
    /// to a taker with the same ID and owner. Closure is detected from economic state, NOT from positionOwner,
    /// so the ownership invariants remain a genuine cross-check.
    function _syncAfterExit(uint256 posId) internal {
        if (_isEconomicallyClosed(posId)) ghosts.closePosition(posId);
    }

    function _isEconomicallyClosed(uint256 posId) internal view returns (bool) {
        Position memory pos = perp.positions(posId);
        return pos.margin == 0 && pos.delta.amount0() == 0 && pos.delta.amount1() == 0
            && perp.makerDetails(posId).liquidity == 0;
    }
}
