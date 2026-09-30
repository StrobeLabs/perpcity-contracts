// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test, stdError} from "forge-std/Test.sol";
import {PerpAmmLogic} from "src/libraries/PerpAmmLogic.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {PerpStorage, SolvencyState, FeeFund, SwapResult} from "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

/// @dev Minimal harness exposing the internal `PerpAmmLogic.accrueSwapFees` and
/// `PerpLogic.removeSwapFeesFromMargin` over a controllable `PerpStorage`, so the swap-fee
/// solvency accounting can be exercised against arbitrary bad-debt states without standing
/// up a full market.
contract SwapFeeSolvencyHarness {
    PerpStorage internal s;

    function seed(uint128 badDebt_, uint128 totalMargin_) external {
        s.solvencyState.badDebt = badDebt_;
        s.solvencyState.totalMargin = totalMargin_;
    }

    function solvencyState() external view returns (SolvencyState memory) {
        return s.solvencyState;
    }

    function feeFund() external view returns (FeeFund memory) {
        return s.feeFund;
    }

    function accrueAndRemove(uint256 volume, uint256 protocolFee, uint24 creatorFee, uint24 insuranceFee)
        external
        returns (SwapResult memory sr)
    {
        (sr.protocolFeeAmt, sr.creatorFeeAmt, sr.insuranceFeeAmt, sr.feeFundFeeAmt) =
            PerpAmmLogic.accrueSwapFees(s, volume, protocolFee, creatorFee, insuranceFee);
        sr.badDebtRepaid = sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt - sr.feeFundFeeAmt;
        PerpLogic.removeSwapFeesFromMargin(s, sr);
    }

    function removeSwapFeesFromMargin(SwapResult memory sr) external {
        PerpLogic.removeSwapFeesFromMargin(s, sr);
    }

    function validateSwapFeeRates(uint256 protocolFee, uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
        external
        pure
    {
        PerpAmmLogic.validateSwapFeeRates(protocolFee, creatorFee, insuranceFee, lpFee);
    }
}

contract SwapFeeSolvencyTest is Test {
    // 0.1% protocol, 0.2% creator, 0.3% insurance on a $100 volume
    uint256 internal constant VOLUME = 100e6;
    uint256 internal constant PROTOCOL_FEE = 1000;
    uint24 internal constant CREATOR_FEE = 2000;
    uint24 internal constant INSURANCE_FEE = 3000;
    uint256 internal constant NOMINAL_FEES = 6e5; // 1e5 + 2e5 + 3e5

    SwapFeeSolvencyHarness internal harness;

    function setUp() public {
        harness = new SwapFeeSolvencyHarness();
    }

    function test_accrueSwapFees_NoBadDebt_DebitsNominalFees() public {
        harness.seed(0, 1000e6);
        SwapResult memory sr = harness.accrueAndRemove(VOLUME, PROTOCOL_FEE, CREATOR_FEE, INSURANCE_FEE);

        assertEq(sr.feeFundFeeAmt, NOMINAL_FEES, "net equals nominal when no bad debt");
        assertEq(sr.badDebtRepaid, 0, "no bad debt repaid");
        assertEq(harness.solvencyState().totalMargin, 1000e6 - NOMINAL_FEES);
        FeeFund memory feeFund = harness.feeFund();
        assertEq(feeFund.protocolFees, 1e5);
        assertEq(feeFund.creatorFees, 2e5);
        assertEq(feeFund.insurance, 3e5);
    }

    function test_validateSwapFeeRates_AcceptsAggregateAt100Percent() public view {
        harness.validateSwapFeeRates(0.01e6, 0.49e6, 0.25e6, 0.25e6);
    }

    function test_validateSwapFeeRates_RevertsWhenAggregateExceeds100Percent() public {
        vm.expectRevert(Errors.AggregateSwapFeesTooHigh.selector);
        harness.validateSwapFeeRates(0.01e6, 0.49e6, 0.25e6, 0.25e6 + 1);
    }

    function test_validateSwapFeeRates_RevertsWithoutOverflowForArbitraryProtocolFee() public {
        vm.expectRevert(Errors.AggregateSwapFeesTooHigh.selector);
        harness.validateSwapFeeRates(type(uint256).max, 0, 0, 0);
    }

    function test_accrueSwapFees_BadDebt_DebitsOnlyLiveClaims() public {
        harness.seed(50e6, 100e6); // debt/(margin+debt) = 1/3, so a third of non-insurance fees are diverted
        SwapResult memory sr = harness.accrueAndRemove(VOLUME, PROTOCOL_FEE, CREATOR_FEE, INSURANCE_FEE);

        // protocol+creator (3e5): a third socialized to debt, remainder credited pro rata;
        // insurance (3e5): fully consumed by debt repayment
        assertEq(sr.feeFundFeeAmt, 2e5, "only the post-repayment portion is a live claim");
        assertEq(sr.badDebtRepaid, 4e5, "badDebtRepaid is nominal minus live claims");
        FeeFund memory feeFund = harness.feeFund();
        assertEq(feeFund.protocolFees, 66666); // floor(2e5 * 1e5 / 3e5)
        assertEq(feeFund.creatorFees, 133334);
        assertEq(feeFund.insurance, 0);

        SolvencyState memory solvency = harness.solvencyState();
        assertEq(solvency.badDebt, 50e6 - 4e5, "diverted fees repaid bad debt");
        assertEq(solvency.totalMargin, 100e6 - 2e5, "margin debited by live claims only");

        // conservation: nominal fees = live claims + bad debt repaid
        assertEq(sr.feeFundFeeAmt + sr.badDebtRepaid, NOMINAL_FEES);
    }

    /// @dev M-05 regression: with `totalMargin` below the nominal fee amount and all fees consumed
    /// by bad-debt repayment, `totalMargin` must be left untouched. Against the pre-fix code the
    /// unchecked nominal-fee subtraction wrapped `totalMargin` to a near-`type(uint128).max` value,
    /// inflating the loss-socialization denominator so future haircuts rounded to zero.
    function test_removeSwapFees_M05_NoWrapWhenFeesFullyRepayDebt() public {
        harness.seed(1e12, 1000); // debt >= margin, margin far below nominal fees
        SwapResult memory sr = harness.accrueAndRemove(VOLUME, PROTOCOL_FEE, CREATOR_FEE, INSURANCE_FEE);

        assertEq(sr.feeFundFeeAmt, 0, "all fees diverted to bad debt");
        assertEq(sr.badDebtRepaid, NOMINAL_FEES, "entire nominal fee repaid bad debt");
        SolvencyState memory solvency = harness.solvencyState();
        assertEq(solvency.totalMargin, 1000, "margin untouched, not wrapped");
        assertEq(solvency.badDebt, 1e12 - NOMINAL_FEES);
    }

    /// @dev M-05 regression: an inconsistent state where the live-claim debit exceeds tracked
    /// margin must revert, not silently wrap the socialization denominator.
    function test_removeSwapFees_RevertsOnUnderflow() public {
        harness.seed(0, 100);
        SwapResult memory sr;
        sr.feeFundFeeAmt = 101;
        vm.expectRevert(stdError.arithmeticError);
        harness.removeSwapFeesFromMargin(sr);
    }
}
