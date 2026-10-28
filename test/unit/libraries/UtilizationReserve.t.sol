// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { PerpLiquidationLogic } from "src/libraries/PerpLiquidationLogic.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import { PerpUtilizationLogic } from "src/libraries/PerpUtilizationLogic.sol";
import { PerpStorage, Position, SolvencyState, Taker } from "src/libraries/Structs.sol";

contract UtilizationReserveHarness {
    PerpStorage internal s;

    function seed(uint128 badDebt, uint128 totalMargin) external {
        s.solvencyState = SolvencyState(badDebt, totalMargin);
    }

    function setPayments(uint256 longTotal, uint256 shortTotal, uint256 longReserve, uint256 shortReserve) external {
        s.cumls.longUtilPaymentsX96 = longTotal;
        s.cumls.shortUtilPaymentsX96 = shortTotal;
        s.cumls.longReserveUtilPaymentsX96 = longReserve;
        s.cumls.shortReserveUtilPaymentsX96 = shortReserve;
    }

    /// @dev Checkpoints the side `perpDelta` holds, as a write path does for the balance it stores.
    function checkpoint(int128 perpDelta) external {
        s.takers[1] = PerpLogic.currentTaker(s, perpDelta);
    }

    function settle(int128 perpDelta) external returns (uint256 insuranceCredit) {
        insuranceCredit = PerpLogic.realizeReserve(s, 1, s.takers[1], perpDelta);
        PerpLogic.removeReserveFromMargin(s, insuranceCredit);
        s.takers[1] = PerpLogic.currentTaker(s, perpDelta);
    }

    function close(int128 perpDelta, int256 equity) external returns (uint256 remainingEquity) {
        uint256 insuranceCredit = PerpLogic.realizeReserve(s, 1, s.takers[1], perpDelta);
        remainingEquity = PerpLiquidationLogic.accountBadDebt(s, equity);
        PerpLogic.removeReserveFromMargin(s, insuranceCredit);
        s.takers[1] = PerpLogic.currentTaker(s, perpDelta);
    }

    function pendingUtil(int128 perpDelta) external view returns (uint256 util) {
        Position memory pos;
        pos.delta = toBalanceDelta(perpDelta, 0);
        (,, util) = PerpLogic.takerFeesAccrued(s, s.takers[1], pos);
    }

    function taker() external view returns (Taker memory) {
        return s.takers[1];
    }

    function state() external view returns (uint128 badDebt, uint128 totalMargin, uint80 insurance) {
        return (s.solvencyState.badDebt, s.solvencyState.totalMargin, s.feeFund.insurance);
    }
}

/// @dev Taker adjust/liquidate/backstop settle the old side and finalize its reserve credit.
/// Reserve math and debt repayment live here; entry-point suites assert their own ordering and payloads.
contract UtilizationReserveTest is Test {
    using FixedPointMathLib for uint256;

    UtilizationReserveHarness internal harness;

    function setUp() public {
        harness = new UtilizationReserveHarness();
        harness.setPayments(7 * Q96, 13 * Q96, 5 * Q96, 11 * Q96);
    }

    // Happy paths

    function test_reserve_BelowBadDebtStaysInMargin() public {
        harness.seed(7e6, 100e6);
        assertEq(harness.pendingUtil(1e6), 7e6);

        vm.expectEmit(address(harness));
        emit IPerp.UtilizationReserveRealized(1, 5e6, 5e6, 0);
        assertEq(harness.settle(1e6), 0);

        _assertState(2e6, 100e6, 0);
    }

    function test_reserve_ExcessBuildsInsuranceAfterDebtRepayment() public {
        harness.seed(3e6, 100e6);

        vm.expectEmit(address(harness));
        emit IPerp.UtilizationReserveRealized(1, 5e6, 3e6, 2e6);
        assertEq(harness.settle(1e6), 2e6);

        _assertState(0, 98e6, 2e6);
    }

    function test_reserve_RepeatedSettlementDoesNotChargeAgain() public {
        harness.seed(3e6, 100e6);
        harness.settle(1e6);
        assertEq(harness.pendingUtil(1e6), 0);

        vm.expectEmit(false, false, false, false, address(harness), 0);
        emit IPerp.UtilizationReserveRealized(0, 0, 0, 0);
        vm.expectEmit(false, false, false, false, address(harness), 0);
        emit IPerp.UtilizationReserveRemovedFromMargin(0, 0);
        assertEq(harness.settle(1e6), 0);
        _assertState(0, 98e6, 2e6);
    }

    function test_reserve_ShortUsesShortPaymentCheckpoint() public {
        harness.seed(7e6, 100e6);
        assertEq(harness.pendingUtil(-1e6), 13e6);

        vm.expectEmit(address(harness));
        emit IPerp.UtilizationReserveRealized(1, 11e6, 7e6, 4e6);
        assertEq(harness.settle(-1e6), 4e6);

        _assertState(0, 96e6, 4e6);
    }

    function test_reserve_SideFlipCheckpointsTheNewSide() public {
        harness.seed(0, 100e6);
        harness.checkpoint(1e6);
        harness.setPayments(14 * Q96, 24 * Q96, 10 * Q96, 20 * Q96);
        assertEq(harness.pendingUtil(1e6), 7e6);
        assertEq(harness.settle(1e6), 5e6);

        Taker memory taker = harness.taker();
        assertEq(taker.lastUtilPaymentsX96, 14 * Q96);
        assertEq(taker.lastReserveUtilPaymentsX96, 10 * Q96);

        // A flip settles the old side (above) and checkpoints the new side at the flip's cumulatives.
        harness.checkpoint(-2e6);
        taker = harness.taker();
        assertEq(taker.lastUtilPaymentsX96, 24 * Q96);
        assertEq(taker.lastReserveUtilPaymentsX96, 20 * Q96);

        harness.setPayments(15 * Q96, 27 * Q96, 11 * Q96, 22 * Q96);
        assertEq(harness.pendingUtil(-2e6), 6e6);
        assertEq(harness.settle(-2e6), 4e6);
        assertEq(harness.pendingUtil(-2e6), 0);
        _assertState(0, 91e6, 9e6);
    }

    function test_reserve_FractionalChargeCannotCreateUnbackedInsurance() public {
        harness.seed(0, 100);
        harness.setPayments(Q96 / 3, 0, Q96 / 3, 0);
        assertEq(harness.pendingUtil(1), 1);
        assertEq(harness.settle(1), 0);
        _assertState(0, 100, 0);
    }

    function test_reserve_InsolventCloseRecognizesLossAfterRepayingOldDebt() public {
        harness.seed(7e6, 100e6);

        vm.expectEmit(address(harness));
        emit IPerp.UtilizationReserveRealized(1, 5e6, 5e6, 0);
        assertEq(harness.close(1e6, -9e6), 0);

        _assertState(11e6, 100e6, 0);
    }

    function test_reserve_InsolventCloseCoversLossBeforeFinalDebit() public {
        harness.seed(3e6, 1e6);

        vm.expectEmit(address(harness));
        emit IPerp.UtilizationReserveRealized(1, 5e6, 3e6, 2e6);
        assertEq(harness.close(1e6, -4e6), 0);

        _assertState(2e6, 1e6, 0);
    }

    function test_split_CapsMakerRewardsAtEligibleOpenInterest() public pure {
        (uint256 reward, uint256 reserveX96) = PerpUtilizationLogic.split(Q96 / 5, 100e6, 40e6);
        assertEq(reward, 7_999_999);
        assertEq(reserveX96.fullMulDiv(100e6, Q96), 12_000_000);
        (reward, reserveX96) = PerpUtilizationLogic.split(Q96, 100, 0);
        assertEq(reward, 0);
        assertEq(reserveX96, Q96);
        (reward, reserveX96) = PerpUtilizationLogic.split(Q96, 0, 100);
        assertEq(reward, 0);
        assertEq(reserveX96, 0);
        (reward, reserveX96) = PerpUtilizationLogic.split(Q96, 100, 200);
        assertEq(reward, 100);
        assertEq(reserveX96, 0);
    }

    // Helpers

    function _assertState(uint128 expectedDebt, uint128 expectedMargin, uint80 expectedInsurance) internal view {
        (uint128 badDebt, uint128 totalMargin, uint80 insurance) = harness.state();
        assertEq(badDebt, expectedDebt, "bad debt");
        assertEq(totalMargin, expectedMargin, "total margin");
        assertEq(insurance, expectedInsurance, "insurance");
    }
}
