// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { SolvencyState, FeeFund, SwapResult } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

contract SwapFeeSolvencyTest is Base {
    using SafeCastLib for *;

    // 0.1% protocol, 0.2% creator, 0.3% insurance fee rates on a $100 volume
    uint256 internal constant VOLUME = 100e6;
    uint256 internal constant PROTOCOL_FEE_RATE = 1000;
    uint24 internal constant CREATOR_FEE_RATE = 2000;
    uint24 internal constant INSURANCE_FEE_RATE = 3000;

    // the fee amounts those rates charge on VOLUME
    uint256 internal constant PROTOCOL_FEES = 1e5;
    uint256 internal constant CREATOR_FEES = 2e5;
    uint256 internal constant INSURANCE_FEES = 3e5;
    uint256 internal constant NOMINAL_FEES = PROTOCOL_FEES + CREATOR_FEES + INSURANCE_FEES;

    // Happy paths

    function test_accrueSwapFees_NoBadDebt_DebitsNominalFees() public {
        _seed(0, 1000e6);
        SwapResult memory sr = _accrueAndRemove(VOLUME, PROTOCOL_FEE_RATE, CREATOR_FEE_RATE, INSURANCE_FEE_RATE);

        assertEq(sr.feeFundFeeAmt, NOMINAL_FEES, "net equals nominal when no bad debt");
        assertEq(perp.solvencyState().totalMargin, 1000e6 - NOMINAL_FEES);
        FeeFund memory feeFund = perp.feeFund();
        FeeFund memory expectedFees = FeeFund({
            insurance: INSURANCE_FEES.toUint80(),
            creatorFees: CREATOR_FEES.toUint80(),
            protocolFees: PROTOCOL_FEES.toUint80()
        });
        assertEq(feeFund, expectedFees);
    }

    function test_accrueSwapFees_NoBadDebt_ExactMarginCoversFees() public {
        _seed(0, uint128(NOMINAL_FEES));
        perp.setProtocolFee(PROTOCOL_FEE_RATE);
        SwapResult memory sr;
        (sr.protocolFeeAmt, sr.creatorFeeAmt, sr.insuranceFeeAmt, sr.feeFundFeeAmt) =
            perp.accrueSwapFees(VOLUME, VOLUME * CREATOR_FEE_RATE, VOLUME * INSURANCE_FEE_RATE);
        vm.expectEmit(address(perp));
        emit IPerp.SwapFeesRemovedFromMargin(NOMINAL_FEES, 0);
        perp.removeSwapFeesFromMargin(sr);

        assertEq(sr.feeFundFeeAmt, NOMINAL_FEES);
        assertEq(perp.feeFund(), FeeFund(INSURANCE_FEES.toUint80(), CREATOR_FEES.toUint80(), PROTOCOL_FEES.toUint80()));
        assertEq(perp.solvencyState(), SolvencyState(0, 0));
    }

    function test_accrueSwapFees_BadDebt_DebitsOnlyLiveClaims() public {
        _seed(50e6, 100e6); // debt/(margin+debt) = 1/3, so a third of non-insurance fees are diverted
        SwapResult memory sr = _accrueAndRemove(VOLUME, PROTOCOL_FEE_RATE, CREATOR_FEE_RATE, INSURANCE_FEE_RATE);

        // protocol+creator (3e5): a third socialized to debt, remainder credited pro rata;
        // insurance (3e5): fully consumed by debt repayment
        assertEq(sr.feeFundFeeAmt, 2e5, "only the post-repayment portion is a live claim");
        FeeFund memory feeFund = perp.feeFund();
        assertEq(feeFund, FeeFund(0, 133_334, 66_666)); // floor(2e5 * 1e5 / 3e5)

        SolvencyState memory solvency = perp.solvencyState();
        assertEq(solvency, SolvencyState(50e6 - 4e5, 100e6 - 2e5));

        // conservation: nominal fees = live claims + bad debt repaid
        assertEq(sr.feeFundFeeAmt + 4e5, NOMINAL_FEES);
    }

    /// @dev Regression: with `totalMargin` below the nominal fee amount and all fees consumed by bad-debt
    /// repayment, `totalMargin` must be left untouched. An unchecked nominal-fee subtraction would wrap
    /// `totalMargin` to a near-`type(uint128).max` value, inflating the loss-socialization denominator so future
    /// haircuts round to zero.
    function test_removeSwapFeesFromMargin_NoWrapWhenFeesFullyRepayDebt() public {
        _seed(1e12, 1000); // debt >= margin, margin far below nominal fees
        SwapResult memory sr = _accrueAndRemove(VOLUME, PROTOCOL_FEE_RATE, CREATOR_FEE_RATE, INSURANCE_FEE_RATE);

        assertEq(sr.feeFundFeeAmt, 0, "all fees diverted to bad debt");
        SolvencyState memory solvency = perp.solvencyState();
        SolvencyState memory expectedSolvency =
            SolvencyState({ badDebt: (1e12 - NOMINAL_FEES).toUint128(), totalMargin: 1000 });
        assertEq(solvency, expectedSolvency, "margin untouched, not wrapped");
    }

    // Helpers

    function _seed(uint128 badDebt, uint128 totalMargin) internal {
        perp.setSolvencyState(SolvencyState(badDebt, totalMargin));
    }

    /// @dev Accrues the fees on `volume` and removes them from margin, as a swap does.
    function _accrueAndRemove(
        uint256 volume,
        uint256 protocolFee,
        uint24 creatorFee,
        uint24 insuranceFee
    )
        internal
        returns (SwapResult memory sr)
    {
        perp.setProtocolFee(protocolFee);
        (sr.protocolFeeAmt, sr.creatorFeeAmt, sr.insuranceFeeAmt, sr.feeFundFeeAmt) =
            perp.accrueSwapFees(volume, volume * creatorFee, volume * insuranceFee);
        perp.removeSwapFeesFromMargin(sr);
    }
}
