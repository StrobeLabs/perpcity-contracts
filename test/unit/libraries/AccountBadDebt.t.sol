// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Test, stdError} from "forge-std/Test.sol";
import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {PerpStorage} from "src/libraries/Structs.sol";

/// @dev Isolates insurance consumption and uncovered-loss accounting.
contract AccountBadDebtHarness {
    PerpStorage internal s;

    function seed(uint128 badDebt_, uint80 insurance_, uint128 totalMargin_) external {
        s.solvencyState.badDebt = badDebt_;
        s.feeFund.insurance = insurance_;
        s.solvencyState.totalMargin = totalMargin_;
    }

    function badDebt() external view returns (uint128) {
        return s.solvencyState.badDebt;
    }

    function insurance() external view returns (uint80) {
        return s.feeFund.insurance;
    }

    function totalMargin() external view returns (uint128) {
        return s.solvencyState.totalMargin;
    }

    function accountBadDebt(int256 equity) external returns (uint256) {
        return PerpLiquidationLogic.accountBadDebt(s, equity);
    }
}

/// @dev Full maker and taker liquidations recognize deficits through accountBadDebt.
/// Insurance coverage and uncovered-loss arithmetic live here; action suites test their own accounting call.
contract AccountBadDebtTest is Test {
    AccountBadDebtHarness internal harness;

    function setUp() public {
        harness = new AccountBadDebtHarness();
    }

    // Reverts

    function test_accountBadDebt_RevertsOnUint128Overflow() public {
        harness.seed(type(uint128).max - 1, 0, 0);
        harness.accountBadDebt(-1);
        assertEq(harness.badDebt(), type(uint128).max);

        vm.expectRevert(stdError.arithmeticError);
        harness.accountBadDebt(-1);
    }

    // Happy paths

    function test_accountBadDebt_PositiveEquityIsNoOp() public {
        harness.seed(123, 0, 0);
        vm.expectEmit(false, false, false, false, address(harness), 0);
        emit IPerp.BadDebtAccounted(0, 0, 0, 0);
        uint256 remaining = harness.accountBadDebt(int256(500));
        assertEq(remaining, 500, "positive equity returned verbatim");
        assertEq(harness.badDebt(), 123, "bad debt untouched");
    }

    function test_accountBadDebt_InsuranceCoverageCreditsTotalMargin() public {
        harness.seed(0, 1000, 5000);
        vm.expectEmit(address(harness));
        emit IPerp.BadDebtAccounted(400, 400, 600, 0);
        uint256 remaining = harness.accountBadDebt(-400);
        assertEq(remaining, 0);
        assertEq(harness.insurance(), 600, "insurance reserve reduced");
        assertEq(harness.badDebt(), 0, "covered loss is not recorded as bad debt");
        assertEq(harness.totalMargin(), 5400, "covered loss is credited to active totalMargin");
    }

    function test_accountBadDebt_AccumulatesUncoveredLoss() public {
        harness.seed(100, 50, 5000); // prior badDebt 100, insurance 50
        vm.expectEmit(address(harness));
        emit IPerp.BadDebtAccounted(200, 50, 0, 250);
        uint256 remaining = harness.accountBadDebt(-200); // 50 covered by insurance, 150 uncovered
        assertEq(remaining, 0);
        assertEq(harness.insurance(), 0, "insurance drained");
        assertEq(harness.badDebt(), 250, "uncovered 150 added to prior 100");
        assertEq(harness.totalMargin(), 5050, "covered portion credited to active totalMargin");
    }

    function test_accountBadDebt_ZeroEquityIsNoOp() public {
        harness.seed(123, 456, 789);
        vm.expectEmit(false, false, false, false, address(harness), 0);
        emit IPerp.BadDebtAccounted(0, 0, 0, 0);
        assertEq(harness.accountBadDebt(0), 0);
        assertEq(harness.badDebt(), 123);
        assertEq(harness.insurance(), 456);
        assertEq(harness.totalMargin(), 789);
    }
}
