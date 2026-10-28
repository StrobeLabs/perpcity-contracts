// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6, Q96, Q192 } from "src/libraries/Constants.sol";
import { Cumulatives, Position, SwapResult, Taker } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";

/// @dev Small reference for the default, constant-fee, single-segment action fixtures.
/// V4 supplies the trusted swap geometry; protocol accounting is calculated before the action.
library TakerActionExpected {
    using FixedPointMathLib for uint256;
    using SafeCastLib for *;

    function inventoryAfter(IPerp _perp, int256 amount0) internal view returns (int256) {
        (, uint160 sqrtBefore,, uint128 liquidity) = _perp.poolState();
        uint160 sqrtAfter = sqrtPriceAfter(_perp, amount0);
        // The aggregate maker inventory changes by L * (1/sqrtAfter - 1/sqrtBefore).
        return _perp.fundingState().inventoryX96 + int256(uint256(liquidity))
            * (int256(Q192 / sqrtAfter) - int256(Q192 / sqrtBefore));
    }

    /// @dev Single-segment reference at the rates of a constant-fee `Fees` module, such as the default market's.
    function swap(
        IPerp _perp,
        int256 amount0,
        int24 lower,
        int24 upper,
        uint24 protocolFee
    )
        internal
        view
        returns (SwapResult memory)
    {
        require(_perp.solvencyState().badDebt == 0, "reference requires no bad debt");
        Fees fees = Fees(address(_perp.modules().fees));
        (uint24 startFee, uint24 targetFee,, uint24 volatilityScaler,) = fees.lpFeeConfig();
        require(startFee == targetFee && volatilityScaler == 0, "reference requires a constant LP fee");
        return swap(_perp, amount0, lower, upper, protocolFee, fees.cFee(), fees.insFee(), startFee);
    }

    /// @dev Single-segment reference at explicit fee rates: nominal fees, before any bad-debt socialization.
    function swap(
        IPerp _perp,
        int256 amount0,
        int24 lower,
        int24 upper,
        uint24 protocolFee,
        uint24 creatorFee,
        uint24 insuranceFee,
        uint24 lpFee
    )
        internal
        view
        returns (SwapResult memory expected)
    {
        require(_perp.protocolFee() == protocolFee, "unexpected protocol fee");
        (uint256 quote, uint160 sqrtAfter) = _singleSegmentQuote(_perp, amount0, lower, upper);
        expected.delta = toBalanceDelta(amount0.toInt128(), (amount0 > 0 ? -int256(quote) : int256(quote)).toInt128());
        expected.ammPrice = uint256(sqrtAfter).fullMulDiv(sqrtAfter, Q96);
        expected.protocolFeeAmt = quote.fullMulDivUp(protocolFee, E6);
        expected.creatorFeeAmt = quote.fullMulDivUp(creatorFee, E6);
        expected.insuranceFeeAmt = quote.fullMulDivUp(insuranceFee, E6);
        expected.lpFeeAmt = quote.fullMulDivUp(lpFee, E6);
        expected.feeFundFeeAmt = expected.protocolFeeAmt + expected.creatorFeeAmt + expected.insuranceFeeAmt;
        expected.totalFeeAmt = int256(expected.feeFundFeeAmt + expected.lpFeeAmt);
    }

    /// @dev The quote amount of a single-segment swap of `amount0` within (`lower`, `upper`), and the sqrt price after.
    function _singleSegmentQuote(
        IPerp _perp,
        int256 amount0,
        int24 lower,
        int24 upper
    )
        private
        view
        returns (uint256 quote, uint160 sqrtAfter)
    {
        (, uint160 sqrtBefore,, uint128 liquidity) = _perp.poolState();
        require(liquidity != 0, "reference requires active liquidity");
        sqrtAfter = sqrtPriceAfter(_perp, amount0);
        require(
            sqrtBefore > TickMath.getSqrtPriceAtTick(lower) && sqrtBefore < TickMath.getSqrtPriceAtTick(upper)
                && sqrtAfter > TickMath.getSqrtPriceAtTick(lower) && sqrtAfter < TickMath.getSqrtPriceAtTick(upper),
            "reference must not cross a range or bitmap-word boundary"
        );
        quote = SqrtPriceMath.getAmount1Delta(sqrtBefore, sqrtAfter, liquidity, amount0 > 0);
    }

    /// @dev The pool's sqrt price after a single-segment swap of `amount0`.
    function sqrtPriceAfter(IPerp _perp, int256 amount0) internal view returns (uint160) {
        (, uint160 sqrtBefore,, uint128 liquidity) = _perp.poolState();
        if (amount0 == 0) return sqrtBefore;
        return SqrtPriceMath.getNextSqrtPriceFromAmount0RoundingUp(
            sqrtBefore, liquidity, uint256(amount0 < 0 ? -amount0 : amount0), amount0 < 0
        );
    }

    /// @dev The pool tick after a single-segment swap of `amount0`.
    function tickAfter(IPerp _perp, int256 amount0) internal view returns (int24) {
        return TickMath.getTickAtSqrtPrice(sqrtPriceAfter(_perp, amount0));
    }

    /// @dev Settles the stored exposure/checkpoints against already-accrued cumulatives, with signed funding
    /// rounded toward the payer. This does not predict elapsed accrual or call the production fee helper.
    function settlement(
        Position memory position,
        Taker memory taker,
        Cumulatives memory cumulatives
    )
        internal
        pure
        returns (int256 funding, uint256 utilization, uint256 reserve)
    {
        int256 size = position.delta.amount0();
        int256 numerator = size * (cumulatives.fundingX96 - position.lastCumlFundingX96);
        funding = numerator >= 0 ? (numerator + int256(Q96) - 1) / int256(Q96) : numerator / int256(Q96);
        uint256 amount = uint256(size < 0 ? -size : size);
        uint256 utilCumulative = size > 0 ? cumulatives.longUtilPaymentsX96 : cumulatives.shortUtilPaymentsX96;
        uint256 reserveCumulative =
            size > 0 ? cumulatives.longReserveUtilPaymentsX96 : cumulatives.shortReserveUtilPaymentsX96;
        utilization = amount.fullMulDivUp(utilCumulative - taker.lastUtilPaymentsX96, Q96);
        reserve = amount.fullMulDiv(reserveCumulative - taker.lastReserveUtilPaymentsX96, Q96);
    }
}
