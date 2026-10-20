// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {Q96, MIN_OPENING_MARGIN, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

contract OpenMakerFuzzTest is BaseFuzz {
    using SafeTransferLib for address;

    function testFuzz_openMaker_storesPosition(
        uint128 margin,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper,
        address holder
    ) public {
        uint256 balanceBefore = USDC.balanceOf(users.maker1);
        holder = address(uint160(_bound(uint256(uint160(holder)), 1, type(uint160).max)));
        margin = _boundMargin(margin);
        (tickLower, tickUpper) = _boundTickRange(tickLower, tickUpper);
        liquidity = _boundCollateralizedLiquidity(liquidity, margin, tickLower, tickUpper);

        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(perp.positionOwner(posId), holder, "position owner must be the holder");
        Position memory pos = position(perp, posId);
        assertEq(pos.margin, margin, "stored margin must equal input margin");
        assertEq(pos.lastCumlFundingX96, int256(0), "fresh position has zero cuml funding");
        Maker memory m = makerDetails(perp, posId);
        assertEq(m.tickLower, tickLower);
        assertEq(m.tickUpper, tickUpper);
        assertEq(m.liquidity, liquidity);
        assertEq(USDC.balanceOf(users.maker1), balanceBefore - margin, "opener funds the holder's position");
        assertEq(USDC.balanceOf(address(perp)), margin);
    }

    function testFuzz_openMaker_Reverts_MarginRatioTooLow(uint128 liquidity) public {
        uint256 balanceBefore = USDC.balanceOf(users.maker1);
        OpenMakerParams memory params = maker1Params();
        // The default $100 margin cannot collateralize even the lower end of this range.
        params.liquidity = uint128(_bound(uint256(liquidity), 435_000_000, 1e12));

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
        assertEq(perp.nextPosId(), 1, "failed opens must not consume a position id");
        assertEq(USDC.balanceOf(users.maker1), balanceBefore);
    }

    function testFuzz_openMaker_Reverts_MarginTooLow(uint128 margin) public {
        OpenMakerParams memory params = maker1Params();
        params.margin = uint128(_bound(uint256(margin), 0, MIN_OPENING_MARGIN - 1));

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    /// @dev At genesis the mark equals the index. Budget each token leg to a quarter of margin, leaving
    /// collateral for the 100% maker initial ratio and V4 rounding; require at least 16 atoms of total capacity.
    function _boundCollateralizedLiquidity(uint128 liquidity, uint128 margin, int24 lower, int24 upper)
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
}
