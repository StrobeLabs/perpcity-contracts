// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { FeeFund, SolvencyState } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

/// @dev Full maker and taker liquidations recognize deficits through accountBadDebt.
/// Insurance coverage and uncovered-loss arithmetic live here; action suites test their own accounting call.
contract AccountBadDebtTest is Base {
    // Happy paths

    function test_accountBadDebt_PositiveEquityIsNoOp() public {
        _seed(123, 0, 0);
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.BadDebtAccounted(0, 0, 0, 0);
        uint256 remaining = perp.accountBadDebt(int256(500));
        assertEq(remaining, 500, "positive equity returned verbatim");
        assertEq(perp.solvencyState().badDebt, 123, "bad debt untouched");
    }

    function test_accountBadDebt_InsuranceCoverageCreditsTotalMargin() public {
        _seed(0, 1000, 5000);
        vm.expectEmit(address(perp));
        emit IPerp.BadDebtAccounted(400, 400, 600, 0);
        uint256 remaining = perp.accountBadDebt(-400);
        assertEq(remaining, 0);
        assertEq(perp.feeFund().insurance, 600, "insurance reserve reduced");
        assertEq(perp.solvencyState().badDebt, 0, "covered loss is not recorded as bad debt");
        assertEq(perp.solvencyState().totalMargin, 5400, "covered loss is credited to active totalMargin");
    }

    function test_accountBadDebt_AccumulatesUncoveredLoss() public {
        _seed(100, 50, 5000); // prior badDebt 100, insurance 50
        vm.expectEmit(address(perp));
        emit IPerp.BadDebtAccounted(200, 50, 0, 250);
        uint256 remaining = perp.accountBadDebt(-200); // 50 covered by insurance, 150 uncovered
        assertEq(remaining, 0);
        assertEq(perp.feeFund().insurance, 0, "insurance drained");
        assertEq(perp.solvencyState().badDebt, 250, "uncovered 150 added to prior 100");
        assertEq(perp.solvencyState().totalMargin, 5050, "covered portion credited to active totalMargin");
    }

    function test_accountBadDebt_ZeroEquityIsNoOp() public {
        _seed(123, 456, 789);
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.BadDebtAccounted(0, 0, 0, 0);
        assertEq(perp.accountBadDebt(0), 0);
        assertEq(perp.solvencyState().badDebt, 123);
        assertEq(perp.feeFund().insurance, 456);
        assertEq(perp.solvencyState().totalMargin, 789);
    }

    // Helpers

    function _seed(uint128 badDebt, uint80 insurance, uint128 totalMargin) internal {
        perp.setSolvencyState(SolvencyState(badDebt, totalMargin));
        perp.setFeeFund(FeeFund(insurance, 0, 0));
    }
}
