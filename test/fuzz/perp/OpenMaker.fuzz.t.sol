// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { Q192, Q96, USDC } from "src/libraries/Constants.sol";
import { FundingState, Maker, Position } from "src/libraries/Structs.sol";

import { BaseFuzz } from "../BaseFuzz.sol";

contract OpenMakerFuzzTest is BaseFuzz {
    using SafeTransferLib for address;

    // Happy paths

    function testFuzz_openMaker_StoresPosition(
        uint128 margin,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper,
        address holder
    )
        public
    {
        uint256 balanceBefore = USDC.balanceOf(users.maker1);
        holder = address(uint160(_bound(uint256(uint160(holder)), 1, type(uint160).max)));
        margin = _boundMargin(margin);
        (tickLower, tickUpper) = _boundTickRange(tickLower, tickUpper);
        liquidity = _boundCollateralizedLiquidity(liquidity, margin, tickLower, tickUpper);

        uint256 expectedId = perp.nextPosId();
        (, uint160 sqrtPrice,,) = perp.poolState();
        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(makerParams(holder, margin, tickLower, tickUpper, liquidity));
        Position memory expectedPosition = Position({
            delta: addLiquidityDelta(tickLower, tickUpper, liquidity, sqrtPrice),
            margin: margin,
            lastCumlFundingX96: 0
        });

        assertEq(posId, expectedId);
        assertEq(perp.nextPosId(), expectedId + 1);
        assertEq(perp.positions(posId), expectedPosition);
        FundingState memory fs = perp.fundingState();
        FundingState memory expectedFunding = FundingState({
            baseX96: int256(expectedPosition.delta.amount0()) * int256(Q96),
            inventoryX96: _inventoryX96(liquidity, tickLower, tickUpper, sqrtPrice),
            makerLiquidity: liquidity
        });
        assertEq(fs, expectedFunding);
        assertEq(perp.solvencyState().totalMargin, margin);
        assertEq(perp.positionOwner(posId), holder, "position owner must be the holder");
        Maker memory expectedMaker;
        expectedMaker.tickLower = tickLower;
        expectedMaker.tickUpper = tickUpper;
        expectedMaker.liquidity = liquidity;
        assertEq(perp.makerDetails(posId), expectedMaker);
        assertEq(USDC.balanceOf(users.maker1), balanceBefore - margin, "opener funds the holder's position");
        assertEq(USDC.balanceOf(address(perp)), margin);
    }

    // Helpers

    /// @dev At genesis the mark equals the index. Budget each token leg to a quarter of margin, leaving
    /// collateral for the 100% maker initial ratio and V4 rounding; require at least 16 atoms of total capacity.
    function _boundCollateralizedLiquidity(
        uint128 liquidity,
        uint128 margin,
        int24 lower,
        int24 upper
    )
        internal
        view
        returns (uint128)
    {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint128 minLiquidity = LiquidityAmounts.getLiquidityForAmount0(sqrtLower, sqrtUpper, 16) + 1;
        uint128 maxLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPrice, sqrtLower, sqrtUpper, uint256(margin) / 4 / (INITIAL_INDEX / Q96), uint256(margin) / 4
        );
        return uint128(_bound(uint256(liquidity), minLiquidity, maxLiquidity));
    }

    /// @dev The perp inventory, scaled by 2^96, that `liquidity` over the range holds with the pool at `sqrtPrice`.
    function _inventoryX96(
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint160 sqrtPrice
    )
        internal
        pure
        returns (int256)
    {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 clamped = sqrtPrice < sqrtLower ? sqrtLower : sqrtPrice > sqrtUpper ? sqrtUpper : sqrtPrice;
        return int256(uint256(liquidity)) * (int256(Q192 / clamped) - int256(Q192 / sqrtUpper));
    }
}
