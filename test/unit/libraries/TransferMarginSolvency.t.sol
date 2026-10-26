// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { USDC } from "src/libraries/Constants.sol";
import { SolvencyState, WithdrawalConfig } from "src/libraries/Structs.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";

import { Base } from "../../Base.sol";

/// @dev Maker/taker margin changes, liquidations, backstops and closes use transferMargin for USDC routing.
/// This suite owns deposit/payout socialization; entry-point suites assert their own amounts and recipients.
contract TransferMarginSolvencyTest is Base {
    using SafeCastLib for *;

    function setUp() public override {
        super.setUp();
        // `Base` funds every user; payout assertions read the recipient's balance from zero.
        deal(USDC, users.taker1, 0);
    }

    // Happy paths

    function test_transferMargin_DepositAddsFullAmount() public {
        _seed(0, 100e6);
        deal(USDC, users.taker1, 25e6);
        vm.startPrank(users.taker1);
        SafeTransferLib.safeApprove(USDC, address(perp), 25e6);

        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(25e6, 125e6);
        perp.transferMargin(25e6, address(0));
        vm.stopPrank();
        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 0);

        assertEq(perp.solvencyState().totalMargin, 125e6);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), 25e6);
    }

    function test_transferMargin_ZeroDeltaIsNoOp() public {
        _seed(50e6, 100e6);
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.MarginTransferred(0, 0);

        perp.transferMargin(0, users.taker1);

        assertEq(perp.solvencyState(), SolvencyState(50e6, 100e6));
        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 0);
    }

    function test_transferMargin_WithdrawalNoBadDebt_DebitsFullAmount() public {
        _seed(0, 100e6);
        deal(USDC, address(perp), 100e6);

        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-25e6, 75e6);
        perp.transferMargin(-25e6, users.taker1);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), 75e6);

        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 25e6, "no haircut without bad debt");
        assertEq(perp.solvencyState().totalMargin, 75e6);
    }

    /// @dev Regression: while bad debt exists, a withdrawal pays the post-haircut amount, so `totalMargin` must be
    /// debited only by the USDC actually paid out. Debiting the full requested amount, although the haircut cash
    /// stays in the pool, would systematically deflate the loss-socialization denominator toward an underflow.
    function test_transferMargin_WithdrawalWithBadDebt_DebitsOnlyPaidAmount() public {
        _seed(50e6, 100e6); // debt/(margin+debt) = 1/3: withdrawals are haircut a third
        deal(USDC, address(perp), 100e6);
        uint128 haircut = 3_333_334; // ceil(10e6 * 50e6 / 150e6)

        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(10e6, haircut, 50e6 - haircut);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-10e6, 100e6 - (10e6 - haircut));
        perp.transferMargin(-10e6, users.taker1);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), 100e6 - (10e6 - haircut));

        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 10e6 - haircut, "recipient paid net of haircut");
        SolvencyState memory solvency = perp.solvencyState();
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: (50e6 - haircut).toUint128(),
            totalMargin: (100e6 - (10e6 - haircut)).toUint128()
        });
        assertEq(solvency, expectedSolvency);

        // conservation: requested amount = paid out + bad debt extinguished
        assertEq(uint256(10e6), (10e6 - haircut) + (50e6 - solvency.badDebt));
    }

    function test_transferMargin_SplitRecognizedDebtCannotIncreaseCashPayout() public {
        _assertSplitPayouts(false);
    }

    function test_transferMargin_SplitRecognizedDebtCannotIncreaseFundedEscrow() public {
        _assertSplitPayouts(true);
    }

    // Helpers

    /// @dev The combined claim pays 40 USDC atoms. Two claims pay 39 because each payout rounds its haircut up.
    /// Both paths start with recognized debt.
    function _assertSplitPayouts(bool queue) internal {
        _seed(50, 100);
        deal(USDC, address(perp), 100);
        WithdrawalController escrow;
        if (queue) {
            escrow = new WithdrawalController();
            vm.label(address(escrow), "solvencyController");
            escrow.initialize(
                address(perp), WithdrawalConfig({ capacity: 0, refillPerSecond: 0, challengeWindow: 1 days })
            );
            vm.prank(address(governor));
            perp.setWithdrawalController(address(escrow));
        }
        uint256 snapshot = vm.snapshotState();
        uint256 combinedPayout = _payoutAgainstReference(60, 100, 50, escrow);
        uint256 combinedRetiredDebt = 50 - perp.solvencyState().badDebt;
        assertEq(combinedPayout, 40);

        assertTrue(vm.revertToState(snapshot));
        uint256 firstPayout = _payoutAgainstReference(7, 100, 50, escrow);
        uint256 splitPayout =
            firstPayout + _payoutAgainstReference(53, 100 - firstPayout, 50 - (7 - firstPayout), escrow);
        SolvencyState memory finalState = perp.solvencyState();
        uint256 splitRetiredDebt = 50 - finalState.badDebt;
        assertEq(splitPayout, 39, "each leg rounds its evolving recognized-debt share upward");
        assertLe(splitPayout, combinedPayout);
        assertGe(splitRetiredDebt, combinedRetiredDebt);
        assertEq(splitPayout + splitRetiredDebt, 60, "gross claim partitions into payment and retired debt");
        assertEq(finalState.totalMargin, 100 - splitPayout);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), 100 - splitPayout);
        if (queue) {
            assertEq(escrow.totalReserved(), splitPayout);
            assertEq(SafeTransferLib.balanceOf(USDC, address(escrow)), splitPayout);
            assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 0);
            vm.warp(block.timestamp + 1 days);
            escrow.release(1);
            escrow.release(2);
            assertEq(escrow.totalReserved(), 0);
            assertEq(SafeTransferLib.balanceOf(USDC, address(escrow)), 0);
        }
        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), splitPayout);
        assertEq(perp.solvencyState(), finalState, "release does not recognize debt twice");
    }

    function _payoutAgainstReference(
        uint128 gross,
        uint256 margin,
        uint256 debt,
        WithdrawalController escrow
    )
        internal
        returns (uint256 payout)
    {
        uint256 numerator = uint256(gross) * debt;
        uint256 denominator = margin + debt;
        uint256 haircut = numerator / denominator + (numerator % denominator == 0 ? 0 : 1);
        if (haircut > debt) haircut = debt;
        payout = gross - haircut;
        uint256 walletBefore = SafeTransferLib.balanceOf(USDC, users.taker1);
        uint256 custodyBefore = SafeTransferLib.balanceOf(USDC, address(perp));
        uint256 claimId = address(escrow) == address(0) ? 0 : escrow.nextClaimId();
        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(gross, haircut, uint128(debt - haircut));
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-int128(gross), uint128(margin - payout));
        perp.transferMargin(-int128(gross), users.taker1);
        SolvencyState memory expectedSolvency =
            SolvencyState({ badDebt: (debt - haircut).toUint128(), totalMargin: (margin - payout).toUint128() });
        assertEq(perp.solvencyState(), expectedSolvency);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), custodyBefore - payout);
        if (claimId == 0) {
            assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), walletBefore + payout);
        } else {
            assertPendingClaim(escrow, claimId, uint128(payout), users.taker1);
            assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), walletBefore);
        }
    }

    function _seed(uint128 badDebt, uint128 totalMargin) internal {
        perp.setRawTvlCap(type(uint256).max);
        perp.setSolvencyState(SolvencyState(badDebt, totalMargin));
    }
}
