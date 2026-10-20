// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

import {BaseFuzz} from "../fuzz/BaseFuzz.sol";
import {TICK_SPACING, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {WidePriceImpact} from "./PerpTestModules.sol";

abstract contract PhysicalCapacityTestBase is BaseFuzz {
    uint128 internal constant FUZZ_MAKER_MARGIN = 1_000e6;
    uint128 internal constant FUZZ_TAKER_MARGIN = 50e6;
    /// @dev One swap's worth of the invariant suite's physical-ledger reconciliation tolerance, in perp atoms.
    uint256 internal constant MAX_CLOSE_DUST = 16;

    function _createWideMarket() internal {
        Modules memory m = modules;
        m.priceImpact = new WidePriceImpact();
        perp = createPerp(m);
    }

    /// @dev Explicit replay of the former pinned seed. Two below-price makers admit three shorts until
    /// oi.short == floor(shortClose); the last full voluntary buy fills one atom short after V4 rounding.
    function _openShortBoundary() internal returns (uint256[2] memory makerIds, uint256[3] memory takerIds) {
        _createWideMarket();
        makerIds[0] = _openMakerAt(users.maker1, 33000, MAKER_2_TICK_LOWER, 276163257);
        makerIds[1] = _openMakerAt(users.maker2, 33000, MAKER_2_TICK_LOWER, 214460177);
        takerIds[0] = openTaker(_takerParams(users.taker1, FUZZ_TAKER_MARGIN, -385105));
        takerIds[1] = openTaker(_takerParams(users.taker2, FUZZ_TAKER_MARGIN, -239293));
        takerIds[2] = openTaker(_takerParams(users.taker1, FUZZ_TAKER_MARGIN, -416897));
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertEq(perp.openInterest().short, shortClose, "setup must reach the short-close boundary");
    }

    function _openMakerAt(address holder, int24 lower, int24 upper, uint128 liquidity) internal returns (uint256) {
        return openMaker(
            OpenMakerParams(holder, FUZZ_MAKER_MARGIN, lower, upper, liquidity, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
    }

    function _removeParams(uint256 posId, uint128 removed) internal pure returns (AdjustMakerParams memory) {
        return AdjustMakerParams(posId, 0, -int128(removed), MIN_AMT0_OUT, MIN_AMT1_OUT, EXPIRE_AFTER);
    }

    function _removeMaker(uint256 posId, uint128 removed) internal {
        AdjustMakerParams memory params = _removeParams(posId, removed);
        address holder = perp.positionOwner(posId);
        vm.prank(holder);
        perp.adjustMaker(params);
    }

    function _closeParams(uint256 posId) internal view returns (AdjustTakerParams memory) {
        int256 closeDelta = -int256(perp.positions(posId).delta.amount0());
        return AdjustTakerParams({
            posId: posId,
            marginDelta: 0,
            perpDelta: closeDelta,
            amt1Limit: closeDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(closeDelta),
            reduceOnly: true,
            deadline: EXPIRE_AFTER
        });
    }

    function _closeFull(uint256 posId) internal {
        AdjustTakerParams memory params = _closeParams(posId);
        address holder = perp.positionOwner(posId);
        vm.prank(holder);
        perp.adjustTaker(params);
    }

    function _assertNoOi() internal view {
        assertEq(perp.openInterest().long, 0);
        assertEq(perp.openInterest().short, 0);
    }

    /// @dev A repair maker sized from at most MAX_CLOSE_DUST atoms of amount0 must restore the fill.
    function _repairShortCloseDust() internal {
        (int24 tick,,,) = perp.poolState();
        int24 tickLower = (tick / TICK_SPACING + 2) * TICK_SPACING;
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount0(
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickLower + TICK_SPACING),
            MAX_CLOSE_DUST
        );
        _openMakerAt(users.maker1, tickLower, tickLower + TICK_SPACING, liquidity);
    }
}
