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
import "../../../src/libraries/SharedStructs.sol";

contract PerpHandler is CommonBase, StdCheats, StdUtils {
    Perp public immutable perp;
    GhostState public immutable ghosts;
    ActorManager public immutable actors;

    int24 internal constant DEFAULT_TICK_LOWER = 36870;
    int24 internal constant DEFAULT_TICK_UPPER = 40950;

    constructor(Perp _perp, GhostState _ghosts, ActorManager _actors) {
        perp = _perp;
        ghosts = _ghosts;
        actors = _actors;
    }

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
        ) returns (
            uint256 posId
        ) {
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

        deal(USDC, actor, uint256(margin));
        vm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        try perp.openTaker(
            OpenTakerParams({
                holder: actor, margin: margin, perpDelta: perpDelta, amt1Limit: perpDelta > 0 ? type(uint128).max : 1
            })
        ) returns (
            uint256 posId
        ) {
            ghosts.addPosition(posId);
            ghosts.recordMarginIn(margin);
            ghosts.bumpOpen();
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
}
