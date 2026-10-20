// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Test, stdError, Vm} from "forge-std/Test.sol";
import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {PerpStorage} from "src/libraries/Structs.sol";

/// @dev Minimal harness exposing the internal `PerpLiquidationLogic.accountBadDebt` over a controllable `PerpStorage`,
/// so the bad-debt accumulator can be seeded near its `uint128` ceiling without standing up a full market.
contract AccountBadDebtHarness {
    PerpStorage internal s;

    function seed(uint128 badDebt_, uint80 insurance_) external {
        s.solvencyState.badDebt = badDebt_;
        s.feeFund.insurance = insurance_;
    }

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

contract AccountBadDebtTest is Test {
    AccountBadDebtHarness internal harness;

    function setUp() public {
        harness = new AccountBadDebtHarness();
    }

    /// @dev L-01 regression: accumulating past `type(uint128).max` must revert, not silently wrap.
    /// Against the pre-fix `unchecked` accumulator this call wrapped `badDebt` to 0 (no revert).
    function test_accountBadDebt_Reverts_OnUint128Overflow() public {
        harness.seed(type(uint128).max, 0);
        vm.expectRevert(stdError.arithmeticError);
        harness.accountBadDebt(-1);
    }

    function test_accountBadDebt_PositiveEquityIsNoOp() public {
        harness.seed(123, 0);
        uint256 remaining = harness.accountBadDebt(int256(500));
        assertEq(remaining, 500, "positive equity returned verbatim");
        assertEq(harness.badDebt(), 123, "bad debt untouched");
    }

    function test_accountBadDebt_FullyCoveredByInsurance() public {
        harness.seed(0, 1000);
        uint256 remaining = harness.accountBadDebt(-400);
        assertEq(remaining, 0);
        assertEq(harness.insurance(), 600, "insurance absorbs the loss");
        assertEq(harness.badDebt(), 0, "no bad debt booked");
    }

    function test_accountBadDebt_InsuranceCoverageCreditsTotalMargin() public {
        harness.seed(0, 1000, 5000);
        uint256 remaining = harness.accountBadDebt(-400);
        assertEq(remaining, 0);
        assertEq(harness.insurance(), 600, "insurance reserve reduced");
        assertEq(harness.badDebt(), 0, "covered loss is not recorded as bad debt");
        assertEq(harness.totalMargin(), 5400, "covered loss is credited to active totalMargin");
    }

    function test_accountBadDebt_AccumulatesUncoveredLoss() public {
        harness.seed(100, 50, 5000); // prior badDebt 100, insurance 50
        uint256 remaining = harness.accountBadDebt(-200); // 50 covered by insurance, 150 uncovered
        assertEq(remaining, 0);
        assertEq(harness.insurance(), 0, "insurance drained");
        assertEq(harness.badDebt(), 250, "uncovered 150 added to prior 100");
        assertEq(harness.totalMargin(), 5050, "covered portion credited to active totalMargin");
    }

    function test_accountBadDebt_AccumulatesUpToMax() public {
        harness.seed(type(uint128).max - 10, 0);
        harness.accountBadDebt(-10);
        assertEq(harness.badDebt(), type(uint128).max, "accumulates exactly to the uint128 cap without reverting");
    }

    /// @dev Event-visibility regression: a fully insured loss consumes insurance, so it must emit
    /// BadDebtAccounted with the explicit consumed amount. Pre-fix this branch emitted nothing,
    /// leaving event-only insurance monitors blind to insured loss events.
    function test_accountBadDebt_FullyInsured_EmitsConsumption() public {
        harness.seed(100, 1000);
        vm.expectEmit(address(harness));
        emit IPerp.BadDebtAccounted(400, 400, 600, 100);
        harness.accountBadDebt(-400);
    }

    /// @dev The underinsured branch now reports the consumed amount explicitly (the pre-depletion
    /// insurance balance) instead of forcing consumers to infer it from pre-state.
    function test_accountBadDebt_Underinsured_EmitsExplicitConsumption() public {
        harness.seed(100, 50);
        vm.expectEmit(address(harness));
        emit IPerp.BadDebtAccounted(200, 50, 0, 250);
        harness.accountBadDebt(-200);
    }

    function test_accountBadDebt_PositiveEquity_EmitsNothing() public {
        harness.seed(100, 1000);
        vm.recordLogs();
        harness.accountBadDebt(int256(500));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 0, "no accounting happened, no event");
    }
}
