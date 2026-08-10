// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_OPENING_MARGIN} from "../../src/libraries/Constants.sol";
import {GhostState} from "../../test/invariant/ghosts/GhostState.sol";
import {ActorManager} from "../../test/invariant/handlers/ActorManager.sol";
import "../../src/libraries/Structs.sol";

/// @title AdversarialHandler
/// @notice Drives ALL eight trading entry points, not the two the default PerpHandler covers.
///
/// The default invariant handler exercises only {openMaker, openTaker, donate, advanceTime,
/// touch}. That is why every liquidation/backstop/adjust finding in the audit was found by
/// hand and never by the fuzzer: those code paths were literally never called. This handler
/// closes that gap and adds an adversarial price-pusher so positions actually reach
/// liquidatable states, instead of the fuzzer only ever observing healthy ones.
///
/// Design choices that make liquidations FIRE rather than always revert:
///  * `pushPrice` opens a large one-sided taker to move mark away from index.
///  * `advanceTime` + `touch` accrue funding, which is the mechanism that drags an
///    underequitied position underwater over the run.
///  * a dedicated `liquidator` / `backstopper` actor (distinct from position holders) probes
///    every active position each step; healthy ones revert-and-are-caught, unhealthy ones go
///    through — so the invariants get evaluated in the post-liquidation state.
contract AdversarialHandler is CommonBase, StdCheats, StdUtils {
    Perp public immutable perp;
    GhostState public immutable ghosts;
    ActorManager public immutable actors;

    address public immutable liquidator;
    address public immutable backstopper;

    int24 internal constant DEFAULT_TICK_LOWER = 36870;
    int24 internal constant DEFAULT_TICK_UPPER = 40950;

    // Counters that let the invariant test assert the harness actually reached the paths it
    // claims to cover — a silent-coverage guard so a refactor that stops firing liquidations
    // fails loudly instead of passing vacuously.
    uint256 public liqTakerFired;
    uint256 public liqMakerFired;
    uint256 public backstopTakerFired;
    uint256 public backstopMakerFired;
    uint256 public adjustFired;
    uint256 public closesFired;

    constructor(Perp _perp, GhostState _ghosts, ActorManager _actors) {
        perp = _perp;
        ghosts = _ghosts;
        actors = _actors;
        liquidator = makeAddr("liquidator");
        backstopper = makeAddr("backstopper");
    }

    /* ---------------------------------------------------------------- opens */

    function openMaker(uint256 actorSeed, uint128 marginRaw, uint128 liquidityRaw) external {
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;
        uint128 margin = uint128(bound(uint256(marginRaw), 200e6, 50_000e6));
        uint128 liquidity = uint128(bound(uint256(liquidityRaw), 1e7, 5e8));
        deal(USDC, actor, uint256(margin));
        vm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        try perp.openMaker(
            OpenMakerParams({
                holder: actor,
                margin: margin,
                tickLower: DEFAULT_TICK_LOWER,
                tickUpper: DEFAULT_TICK_UPPER,
                liquidity: liquidity,
                maxAmt0In: type(uint128).max,
                maxAmt1In: type(uint128).max
            })
        ) returns (uint256 posId) {
            ghosts.addPosition(posId);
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
        _openTaker(actor, margin, perpDelta);
    }

    /// @notice Adversarial price move: a large one-sided taker to drive mark off index and
    /// push existing opposite-side positions toward liquidation.
    function pushPrice(uint256 actorSeed, bool long, uint128 sizeRaw) external {
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return;
        uint128 margin = uint128(bound(uint256(sizeRaw), 10e6, 100e6));
        int256 perpDelta = int256(bound(uint256(sizeRaw), 0.1e6, 0.9e6));
        _openTaker(actor, margin, long ? perpDelta : -perpDelta);
    }

    function _openTaker(address actor, uint128 margin, int256 perpDelta) internal {
        deal(USDC, actor, uint256(margin));
        vm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        try perp.openTaker(
            OpenTakerParams({
                holder: actor, margin: margin, perpDelta: perpDelta, amt1Limit: perpDelta > 0 ? type(uint128).max : 1
            })
        ) returns (uint256 posId) {
            ghosts.addPosition(posId);
            ghosts.recordMarginIn(margin);
            ghosts.bumpOpen();
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    /* -------------------------------------------------------------- adjusts */

    function adjustTaker(uint256 posSeed, int128 marginDeltaRaw, int256 perpDeltaRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok) return;
        // takers only
        if (perp.makerDetails(posId).liquidity != 0) return;
        address owner = _ownerOr0(posId);
        if (owner == address(0)) return;

        int128 marginDelta = int128(bound(marginDeltaRaw, -50e6, 50e6));
        int256 perpDelta = bound(perpDeltaRaw, -0.3e6, 0.3e6);
        if (marginDelta > 0) deal(USDC, owner, uint256(int256(marginDelta)));

        vm.startPrank(owner);
        if (marginDelta > 0) SafeTransferLib.safeApprove(USDC, address(perp), uint256(int256(marginDelta)));
        try perp.adjustTaker(
            AdjustTakerParams({posId: posId, marginDelta: marginDelta, perpDelta: perpDelta, amt1Limit: perpDelta > 0 ? type(uint128).max : 1})
        ) {
            adjustFired++;
            if (_ownerOr0(posId) == address(0)) { ghosts.removePosition(posId); ghosts.bumpClose(); closesFired++; }
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    function adjustMaker(uint256 posSeed, int128 marginDeltaRaw, int128 liqDeltaRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok) return;
        if (perp.makerDetails(posId).liquidity == 0) return; // makers only
        address owner = _ownerOr0(posId);
        if (owner == address(0)) return;

        int128 marginDelta = int128(bound(marginDeltaRaw, -50e6, 50e6));
        int128 liqDelta = int128(bound(int256(liqDeltaRaw), -int256(uint256(perp.makerDetails(posId).liquidity)), 1e8));
        if (marginDelta > 0) deal(USDC, owner, uint256(int256(marginDelta)));

        vm.startPrank(owner);
        if (marginDelta > 0) SafeTransferLib.safeApprove(USDC, address(perp), uint256(int256(marginDelta)));
        try perp.adjustMaker(
            AdjustMakerParams({posId: posId, marginDelta: marginDelta, liquidityDelta: liqDelta, amt0Limit: type(uint256).max, amt1Limit: type(uint256).max})
        ) {
            adjustFired++;
            if (_ownerOr0(posId) == address(0)) { ghosts.removePosition(posId); ghosts.bumpClose(); closesFired++; }
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    /* --------------------------------------------------- liquidate / backstop */

    function liquidateTaker(uint256 posSeed, uint128 perpAmountRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok || perp.makerDetails(posId).liquidity != 0) return;
        uint128 perpAmount = uint128(bound(uint256(perpAmountRaw), 1, 0.3e6));
        vm.prank(liquidator);
        try perp.liquidateTaker(posId, liquidator, perpAmount) {
            liqTakerFired++;
            ghosts.bumpLiquidate();
            if (_ownerOr0(posId) == address(0)) { ghosts.removePosition(posId); }
        } catch {
            ghosts.bumpRevert();
        }
    }

    function liquidateMaker(uint256 posSeed, uint128 liqAmountRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok || perp.makerDetails(posId).liquidity == 0) return;
        uint128 liqAmount = uint128(bound(uint256(liqAmountRaw), 1, uint256(perp.makerDetails(posId).liquidity)));
        vm.prank(liquidator);
        try perp.liquidateMaker(posId, liquidator, liqAmount) {
            liqMakerFired++;
            ghosts.bumpLiquidate();
            if (_ownerOr0(posId) == address(0)) { ghosts.removePosition(posId); }
        } catch {
            ghosts.bumpRevert();
        }
    }

    function backstopTaker(uint256 posSeed, uint128 marginInRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok || perp.makerDetails(posId).liquidity != 0) return;
        uint128 marginIn = uint128(bound(uint256(marginInRaw), 0, 500e6));
        deal(USDC, backstopper, marginIn);
        vm.startPrank(backstopper);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);
        try perp.backstopTaker(posId, marginIn, backstopper) {
            backstopTakerFired++;
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    function backstopMaker(uint256 posSeed, uint128 marginInRaw) external {
        (uint256 posId, bool ok) = ghosts.pickPosition(posSeed);
        if (!ok || perp.makerDetails(posId).liquidity == 0) return;
        uint128 marginIn = uint128(bound(uint256(marginInRaw), 0, 500e6));
        deal(USDC, backstopper, marginIn);
        vm.startPrank(backstopper);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);
        try perp.backstopMaker(posId, marginIn, backstopper) {
            backstopMakerFired++;
        } catch {
            ghosts.bumpRevert();
        }
        vm.stopPrank();
    }

    /* --------------------------------------------------------- time / donate */

    function donate(uint128 amountRaw) external {
        uint128 amount = uint128(bound(uint256(amountRaw), 0, 1_000e6));
        if (amount == 0) return;
        address actor = actors.pick(0);
        if (actor == address(0)) return;
        deal(USDC, actor, amount);
        vm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        try perp.donate(amount) {} catch { ghosts.bumpRevert(); }
        vm.stopPrank();
    }

    function advanceTime(uint256 secondsRaw) external {
        uint256 dt = bound(secondsRaw, 1, 1 days);
        vm.warp(block.timestamp + dt);
    }

    function touch() external {
        try perp.touch() {} catch { ghosts.bumpRevert(); }
    }

    /* ----------------------------------------------------------------- utils */

    function _ownerOr0(uint256 posId) internal view returns (address) {
        try perp.ownerOf(posId) returns (address o) { return o; } catch { return address(0); }
    }
}
