// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Structs.sol";
import "./Constants.sol";
import "./Events.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

/// @notice Stateless cash-ledger settlement, executed in the market's storage context.
library PerpAccountingLogic {
    using SafeCastLib for *;
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;

    /// @notice Receives fresh collateral, repaying debt before rebuilding insurance.
    function donate(PerpStorage storage s, uint128 amount) external {
        uint256 remaining = creditInsurance(s.solvencyState, amount);
        s.solvencyState.totalMargin += (uint256(amount) - remaining).toUint128();
        s.feeFund.insurance += remaining.toUint80();
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
        emit Donated(msg.sender, amount, s.solvencyState.badDebt, s.feeFund.insurance);
    }

    /// @notice Allocates gross swap fees and returns only the amount moved into fee buckets.
    function creditSwapFees(PerpStorage storage s, SwapResult memory sr) external returns (uint256 credited) {
        uint256 nonInsurance = sr.protocolFeeAmt + sr.creatorFeeAmt;
        uint256 remaining = socializeLoss(s.solvencyState, nonInsurance);
        if (nonInsurance != 0) {
            uint256 protocol = remaining.fullMulDiv(sr.protocolFeeAmt, nonInsurance);
            s.feeFund.protocolFees += protocol.toUint80();
            s.feeFund.creatorFees += (remaining - protocol).toUint80();
        }
        uint256 insurance = creditInsurance(s.solvencyState, sr.insuranceFeeAmt);
        s.feeFund.insurance += insurance.toUint80();
        credited = remaining + insurance;
    }

    function creditInsurance(SolvencyState storage solvency, uint256 amount) internal returns (uint256 remaining) {
        uint256 payment = amount.min(solvency.badDebt);
        solvency.badDebt -= payment.toUint128();
        return amount - payment;
    }

    /// @notice Uses insurance for a terminal deficit and books only its uncovered portion.
    function accountBadDebt(PerpStorage storage s, int256 equity) external returns (uint256) {
        if (equity >= 0) return equity.toUint256();
        uint256 deficit = equity.abs();
        uint256 covered = deficit.min(s.feeFund.insurance);
        s.feeFund.insurance -= covered.toUint80();
        s.solvencyState.totalMargin += covered.toUint128();
        s.solvencyState.badDebt += (deficit - covered).toUint128();
        emit BadDebtAccounted(deficit, s.feeFund.insurance, s.solvencyState.badDebt);
        return 0;
    }

    // Retire the impaired part of a claim without removing retained cash from total margin.
    function socializeLoss(SolvencyState storage solvency, uint256 amount) internal returns (uint256) {
        uint256 debt = solvency.badDebt;
        if (amount == 0 || debt == 0) return amount;
        uint256 haircut = amount.fullMulDivUp(debt, uint256(solvency.totalMargin) + debt).min(debt);
        solvency.badDebt -= haircut.toUint128();
        emit LossSocialized(amount, haircut, solvency.badDebt);
        return amount - haircut;
    }

    /// @notice Credits deposits and debits actual USDC payouts, preserving gross claim event data.
    function transferMargin(PerpStorage storage s, int128 marginDelta, address to) external {
        if (marginDelta > 0) {
            uint256 amount = uint128(marginDelta);
            s.solvencyState.totalMargin += amount.toUint128();
            SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
        } else if (marginDelta < 0) {
            uint256 payout = socializeLoss(s.solvencyState, int256(marginDelta).abs());
            s.solvencyState.totalMargin -= payout.toUint128();
            if (payout != 0) SafeTransferLib.safeTransfer(USDC, to, payout);
        }
        emit MarginTransferred(marginDelta, s.solvencyState.totalMargin);
    }

    /// @notice Bounds a maker reward by equity after removal and reserves its surviving taker collateral.
    function makerReward(
        Position memory pos,
        int256 settledMargin,
        uint128 remainingLiquidity,
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper,
        uint256 mark,
        uint24 takerLiquidationRatio,
        uint256 requested
    ) external pure returns (uint256) {
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(
            sqrtPrice, sqrtLower, sqrtUpper, remainingLiquidity
        );
        int256 residualPerps = int256(pos.delta.amount0()) + perps.toInt256();
        int256 equity = settledMargin + pos.delta.amount1() + usd.toInt256()
            + residualPerps.sFullMulDiv(mark.toInt256(), Q96, false);
        uint256 residualValue = residualPerps.abs().fullMulDivUp(mark, Q96);
        uint256 reserve = residualValue.fullMulDivUp(takerLiquidationRatio, E6);
        if (equity <= 0 || uint256(equity) <= reserve) return 0;
        uint256 available = uint256(equity) - reserve;
        // A partial maker must still have nonnegative margin; only conversion can carry signed margin in quote debt.
        if (remainingLiquidity != 0) available = available.min(settledMargin > 0 ? uint256(settledMargin) : 0);
        return requested.min(available);
    }
}
