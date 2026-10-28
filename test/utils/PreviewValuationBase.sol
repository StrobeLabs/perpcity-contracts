// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { Maker, Position, PositionPreview } from "src/libraries/Structs.sol";

import { Base } from "../Base.sol";

/// @dev Valuation checks for maker previews on a wide-band market seeded with a deep maker 2 range.
abstract contract PreviewValuationBase is Base {
    using FixedPointMathLib for *;

    // the seed range: deep enough that the valuation trades never exhaust it
    int24 internal constant SEED_TICK_LOWER = 33_000;
    int24 internal constant SEED_TICK_UPPER = 45_000;
    uint128 internal constant SEED_LIQUIDITY = 3e9;
    uint128 internal constant SEED_MARGIN = 100_000e6;

    /// @dev Margin of the maker 1 positions whose valuation the tests check.
    uint128 internal constant VALUATION_MAKER_MARGIN = 50_000e6;
    /// @dev Margin of every valuation trade, so no trade is margin-bound.
    uint128 internal constant VALUATION_TAKER_MARGIN = 10_000e6;

    function assertValuationBounds(uint256 posId) internal view returns (uint256 netNotional, uint256 liquidityValue) {
        PositionPreview memory preview = perp.previewPosition(posId);
        Maker memory maker = perp.makerDetails(posId);
        Position memory pos = perp.positions(posId);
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

    /// @dev Replaces `perp` with a wide-band market seeded with the maker 2 seed range.
    function createValuationPerp() internal {
        perp = createWidePerp();
        openMaker(makerParams(users.maker2, SEED_MARGIN, SEED_TICK_LOWER, SEED_TICK_UPPER, SEED_LIQUIDITY));
    }

    /// @dev Opens `perpDelta` with no fee cap, as taker 1 when long and taker 2 when short.
    function openValuationTaker(int256 perpDelta) internal {
        address holder = perpDelta > 0 ? users.taker1 : users.taker2;
        openTaker(takerParams(holder, VALUATION_TAKER_MARGIN, perpDelta, type(uint256).max));
    }
}
