// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {WidePriceImpact} from "./PerpTestModules.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

abstract contract MakerValuationTestBase is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    uint256 internal valuationNonce;

    function assertValuationBounds(uint256 posId) internal view returns (uint256 netNotional, uint256 liquidityValue) {
        PositionPreview memory preview = perp.previewPosition(posId);
        Maker memory maker = makerDetails(perp, posId);
        Position memory pos = position(perp, posId);
        (, uint160 sqrtPrice,,) = perp.poolState();
        (uint256 perps, uint256 usd) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(maker.tickLower),
            TickMath.getSqrtPriceAtTick(maker.tickUpper),
            maker.liquidity
        );
        int256 netExposure = int256(pos.delta.amount0()) + int256(perps);
        netNotional = uint256(netExposure < 0 ? -netExposure : netExposure).fullMulDiv(preview.markPrice, Q96);
        liquidityValue = perps.fullMulDiv(preview.markPrice, Q96) + usd;
        assertGe(preview.value + 1, netNotional, "value understates net exposure");
        int256 expectedPnl =
            netExposure * int256(preview.markPrice) / int256(Q96) + int256(pos.delta.amount1()) + int256(usd);
        assertApproxEqAbs(preview.unrealizedPnl, expectedPnl, 2, "pnl must equal net exposure at mark plus net cash");
    }

    function createValuationMarket() internal {
        Modules memory m = modules;
        m.priceImpact = new WidePriceImpact();
        perp = createPerp(m);
        openValuationMaker(33000, 45000, 3e9, 100_000e6);
    }

    function openValuationMaker(int24 tickLower, int24 tickUpper, uint128 liquidity, uint128 margin)
        internal
        returns (uint256 posId)
    {
        address holder = address(uint160(0xA0A0000 + ++valuationNonce));
        deal(USDC, holder, margin);
        vm.prank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = openMaker(
            OpenMakerParams(holder, margin, tickLower, tickUpper, liquidity, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
    }

    function openValuationTaker(int256 perpDelta) internal {
        address holder = address(uint160(0xB0B0000 + ++valuationNonce));
        deal(USDC, holder, 10_000e6);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), 10_000e6);
        perp.openTaker(
            OpenTakerParams(
                holder, 10_000e6, perpDelta, perpDelta > 0 ? type(uint256).max : 0, type(uint256).max, EXPIRE_AFTER
            )
        );
        vm.stopPrank();
    }
}
