// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { Position, SolvencyState, Taker, Cumulatives } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

/// @dev Taker adjust/liquidate/backstop settle the old side and finalize its reserve credit.
/// Reserve math and debt repayment live here; entry-point suites assert their own ordering and payloads.
contract UtilizationReserveTest is Base {
    using FixedPointMathLib for uint256;

    /// @dev The taker the suite settles. No position is opened: its checkpoints are written with `setTaker`.
    uint256 internal constant TAKER_ID = 1;

    function setUp() public override {
        super.setUp();
        _setPayments(7 * Q96, 13 * Q96, 5 * Q96, 11 * Q96);
    }

    // Happy paths

    function test_reserve_BelowBadDebtStaysInMargin() public {
        _seed(7e6, 100e6);
        assertEq(_pendingUtil(1e6), 7e6);

        vm.expectEmit(address(perp));
        emit IPerp.UtilizationReserveRealized(TAKER_ID, 5e6, 5e6, 0);
        assertEq(_settle(1e6), 0);

        _assertState(2e6, 100e6, 0);
    }

    function test_reserve_ExcessBuildsInsuranceAfterDebtRepayment() public {
        _seed(3e6, 100e6);

        vm.expectEmit(address(perp));
        emit IPerp.UtilizationReserveRealized(TAKER_ID, 5e6, 3e6, 2e6);
        assertEq(_settle(1e6), 2e6);

        _assertState(0, 98e6, 2e6);
    }

    function test_reserve_RepeatedSettlementDoesNotChargeAgain() public {
        _seed(3e6, 100e6);
        _settle(1e6);
        assertEq(_pendingUtil(1e6), 0);

        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.UtilizationReserveRealized(0, 0, 0, 0);
        uint256 insuranceCredit = perp.realizeReserve(TAKER_ID, 1e6);
        assertEq(insuranceCredit, 0);
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.UtilizationReserveRemovedFromMargin(0, 0);
        perp.removeReserveFromMargin(insuranceCredit);
        _checkpoint(1e6);
        _assertState(0, 98e6, 2e6);
    }

    function test_reserve_ShortUsesShortPaymentCheckpoint() public {
        _seed(7e6, 100e6);
        assertEq(_pendingUtil(-1e6), 13e6);

        vm.expectEmit(address(perp));
        emit IPerp.UtilizationReserveRealized(TAKER_ID, 11e6, 7e6, 4e6);
        assertEq(_settle(-1e6), 4e6);

        _assertState(0, 96e6, 4e6);
    }

    function test_reserve_SideFlipCheckpointsTheNewSide() public {
        _seed(0, 100e6);
        _checkpoint(1e6);
        _setPayments(14 * Q96, 24 * Q96, 10 * Q96, 20 * Q96);
        assertEq(_pendingUtil(1e6), 7e6);
        assertEq(_settle(1e6), 5e6);

        Taker memory taker = perp.takerDetails(TAKER_ID);
        assertEq(taker, Taker(14 * Q96, 10 * Q96));

        // A flip settles the old side (above) and checkpoints the new side at the flip's cumulatives.
        _checkpoint(-2e6);
        taker = perp.takerDetails(TAKER_ID);
        assertEq(taker, Taker(24 * Q96, 20 * Q96));

        _setPayments(15 * Q96, 27 * Q96, 11 * Q96, 22 * Q96);
        assertEq(_pendingUtil(-2e6), 6e6);
        assertEq(_settle(-2e6), 4e6);
        assertEq(_pendingUtil(-2e6), 0);
        _assertState(0, 91e6, 9e6);
    }

    function test_reserve_FractionalChargeCannotCreateUnbackedInsurance() public {
        _seed(0, 100);
        _setPayments(Q96 / 3, 0, Q96 / 3, 0);
        assertEq(_pendingUtil(1), 1);
        assertEq(_settle(1), 0);
        _assertState(0, 100, 0);
    }

    function test_reserve_InsolventCloseRecognizesLossAfterRepayingOldDebt() public {
        _seed(7e6, 100e6);

        vm.expectEmit(address(perp));
        emit IPerp.UtilizationReserveRealized(TAKER_ID, 5e6, 5e6, 0);
        assertEq(_close(1e6, -9e6), 0);

        _assertState(11e6, 100e6, 0);
    }

    function test_reserve_InsolventCloseCoversLossBeforeFinalDebit() public {
        _seed(3e6, 1e6);

        vm.expectEmit(address(perp));
        emit IPerp.UtilizationReserveRealized(TAKER_ID, 5e6, 3e6, 2e6);
        assertEq(_close(1e6, -4e6), 0);

        _assertState(2e6, 1e6, 0);
    }

    function test_split_CapsMakerRewardsAtEligibleOpenInterest() public view {
        (uint256 reward, uint256 reserveX96) = perp.split(Q96 / 5, 100e6, 40e6);
        assertEq(reward, 7_999_999);
        assertEq(reserveX96.fullMulDiv(100e6, Q96), 12_000_000);
        (reward, reserveX96) = perp.split(Q96, 100, 0);
        assertEq(reward, 0);
        assertEq(reserveX96, Q96);
        (reward, reserveX96) = perp.split(Q96, 0, 100);
        assertEq(reward, 0);
        assertEq(reserveX96, 0);
        (reward, reserveX96) = perp.split(Q96, 100, 200);
        assertEq(reward, 100);
        assertEq(reserveX96, 0);
    }

    // Helpers

    function _seed(uint128 badDebt, uint128 totalMargin) internal {
        perp.setSolvencyState(SolvencyState(badDebt, totalMargin));
    }

    function _setPayments(uint256 longTotal, uint256 shortTotal, uint256 longReserve, uint256 shortReserve) internal {
        Cumulatives memory cumls = perp.cumulatives();
        cumls.longUtilPaymentsX96 = longTotal;
        cumls.shortUtilPaymentsX96 = shortTotal;
        cumls.longReserveUtilPaymentsX96 = longReserve;
        cumls.shortReserveUtilPaymentsX96 = shortReserve;
        perp.setCumulatives(cumls);
    }

    /// @dev Checkpoints the side `perpDelta` holds, as a write path does for the balance it stores.
    function _checkpoint(int128 perpDelta) internal {
        perp.setTaker(TAKER_ID, perp.currentTaker(perpDelta));
    }

    function _settle(int128 perpDelta) internal returns (uint256 insuranceCredit) {
        insuranceCredit = perp.realizeReserve(TAKER_ID, perpDelta);
        perp.removeReserveFromMargin(insuranceCredit);
        _checkpoint(perpDelta);
    }

    function _close(int128 perpDelta, int256 equity) internal returns (uint256 remainingEquity) {
        uint256 insuranceCredit = perp.realizeReserve(TAKER_ID, perpDelta);
        remainingEquity = perp.accountBadDebt(equity);
        perp.removeReserveFromMargin(insuranceCredit);
        _checkpoint(perpDelta);
    }

    function _pendingUtil(int128 perpDelta) internal view returns (uint256 util) {
        Position memory pos;
        pos.delta = toBalanceDelta(perpDelta, 0);
        (,, util) = perp.takerFeesAccrued(perp.takerDetails(TAKER_ID), pos);
    }

    function _assertState(uint128 expectedDebt, uint128 expectedMargin, uint80 expectedInsurance) internal view {
        SolvencyState memory solvency = perp.solvencyState();
        assertEq(solvency.badDebt, expectedDebt, "bad debt");
        assertEq(solvency.totalMargin, expectedMargin, "total margin");
        assertEq(perp.feeFund().insurance, expectedInsurance, "insurance");
    }
}
