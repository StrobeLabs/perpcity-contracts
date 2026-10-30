// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Errors } from "src/libraries/Errors.sol";

import { Base } from "../../Base.sol";

/// @dev The shared decision tree lives here; AdjustmentGate tests entry-point selection of admission versus repair.
/// @dev openMaker/openTaker admit new exposure; adjustMaker/adjustTaker may also use the repair branch.
/// This suite owns the shared admission and non-worsening-health decisions.
/// Entry-point suites assert the inputs wired by their own call sites.
contract CheckActionHealthTest is Base {
    // Reverts

    function test_admission_Reverts_OneAtomBelowInitialRatio() public {
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(0.1e6, false, 0, 0, 9, 0, 100);
    }

    function test_admission_Reverts_UnrealizedProfitCannotSupplyMargin() public {
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(0.1e6, false, 0, 0, 9, 100, 100);
    }

    // Below initial margin, only eligible repairs may compare full signed equity.
    function test_repair_Reverts_IneligibleEvenIfHealthImproves() public {
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(1e6, false, 10, 100, 20, 0, 100);
    }

    function test_repair_Reverts_WorsePositiveHealth() public {
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(1e6, true, 20, 100, 19, 0, 100);
    }

    function test_repair_Reverts_FromZeroToNegativeEquity() public {
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(1e6, true, 0, 100, 0, -1, 100);
    }

    function test_repair_Reverts_WorseNegativeHealth() public {
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(1e6, true, -20, 100, 0, -21, 100);
    }

    function test_repair_Reverts_WorseningBelowOneRatioPpm() public {
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(1e6, true, 1_500_001, 2e6, 1_500_000, 0, 2e6);
    }

    // Happy paths

    function test_admission_UnrealizedLossReducesMargin() public {
        perp.checkActionHealth(0.1e6, false, 0, 0, 11, -1, 100);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(0.1e6, false, 0, 0, 11, -2, 100);
    }

    function test_repair_ZeroValuesUseDenominatorOne() public {
        perp.checkActionHealth(2e6, true, 1, 0, 1, 0, 0);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.checkActionHealth(2e6, true, 1, 0, 0, 0, 0);
    }

    // When cash-backed equity meets initial margin, repair eligibility and previous health are irrelevant.
    function test_admission_AtInitialRatio() public view {
        perp.checkActionHealth(0.1e6, false, 100, 1, 10, 0, 100);
    }

    function test_repair_EqualPositiveHealth() public view {
        perp.checkActionHealth(1e6, true, 20, 100, 10, 0, 50);
    }

    function test_repair_ImprovedPositiveHealthUsesFullEquity() public view {
        perp.checkActionHealth(1e6, true, 20, 100, 10, 11, 100);
    }

    function test_repair_RecoversFromNegativeToZeroEquity() public view {
        perp.checkActionHealth(1e6, true, -1, 100, 0, 0, 100);
    }

    function test_repair_EqualNegativeHealth() public view {
        perp.checkActionHealth(1e6, true, -20, 100, 0, -10, 50);
    }

    function test_repair_ImprovedNegativeHealth() public view {
        perp.checkActionHealth(1e6, true, -20, 100, 0, -19, 100);
    }
}
