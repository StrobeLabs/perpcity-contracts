// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Compiles the token artifact loaded by deployCodeTo.
import { TestnetUSDC } from "../../utils/TestnetUSDC.sol"; // solhint-disable-line no-unused-import
import { Defaults } from "../../utils/Defaults.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import { ClaimStatus, PerpStorage, SolvencyState, WithdrawalConfig } from "src/libraries/Structs.sol";
import { USDC } from "src/libraries/Constants.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";

/// @dev Minimal harness exposing the internal `PerpLogic.transferMargin` over a controllable
/// `PerpStorage`, so payout socialization against `totalMargin` can be exercised for arbitrary
/// bad-debt states without standing up a full market.
contract TransferMarginSolvencyHarness {
    PerpStorage internal s;

    function seed(uint128 badDebt_, uint128 totalMargin_) external {
        s.tvlCap = type(uint256).max;
        s.solvencyState.badDebt = badDebt_;
        s.solvencyState.totalMargin = totalMargin_;
    }

    function solvencyState() external view returns (SolvencyState memory) {
        return s.solvencyState;
    }

    function setWithdrawalController(address controller) external {
        s.withdrawalController = controller;
    }

    function transferMargin(int128 marginDelta, address to) external {
        PerpLogic.transferMargin(s, marginDelta, to);
    }
}

/// @dev Maker/taker margin changes, liquidations, backstops and closes use transferMargin for USDC routing.
/// This suite owns deposit/payout socialization; entry-point suites assert their own amounts and recipients.
contract TransferMarginSolvencyTest is Defaults {
    TransferMarginSolvencyHarness internal harness;

    function setUp() public {
        createUsers();
        deployCodeTo("TestnetUSDC.sol", abi.encode(users.owner), USDC);
        harness = new TransferMarginSolvencyHarness();
    }

    // Happy paths

    function test_transferMargin_DepositAddsFullAmount() public {
        harness.seed(0, 100e6);
        deal(USDC, users.taker1, 25e6);
        vm.startPrank(users.taker1);
        SafeTransferLib.safeApprove(USDC, address(harness), 25e6);

        vm.expectEmit(address(harness));
        emit IPerp.MarginTransferred(25e6, 125e6);
        harness.transferMargin(25e6, address(0));
        vm.stopPrank();
        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 0);

        assertEq(harness.solvencyState().totalMargin, 125e6);
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), 25e6);
    }

    function test_transferMargin_ZeroDeltaOnlyEmitsCurrentMargin() public {
        harness.seed(50e6, 100e6);
        vm.expectEmit(address(harness));
        emit IPerp.MarginTransferred(0, 100e6);

        harness.transferMargin(0, users.taker1);

        assertEq(harness.solvencyState().totalMargin, 100e6);
        assertEq(harness.solvencyState().badDebt, 50e6);
        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 0);
    }

    function test_transferMargin_WithdrawalNoBadDebt_DebitsFullAmount() public {
        harness.seed(0, 100e6);
        deal(USDC, address(harness), 100e6);

        vm.expectEmit(address(harness));
        emit IPerp.MarginTransferred(-25e6, 75e6);
        harness.transferMargin(-25e6, users.taker1);
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), 75e6);

        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 25e6, "no haircut without bad debt");
        assertEq(harness.solvencyState().totalMargin, 75e6);
    }

    /// @dev Regression: while bad debt exists, a withdrawal pays the post-haircut amount, so `totalMargin` must be
    /// debited only by the USDC actually paid out. Debiting the full requested amount, although the haircut cash
    /// stays in the pool, would systematically deflate the loss-socialization denominator toward an underflow.
    function test_transferMargin_WithdrawalWithBadDebt_DebitsOnlyPaidAmount() public {
        harness.seed(50e6, 100e6); // debt/(margin+debt) = 1/3: withdrawals are haircut a third
        deal(USDC, address(harness), 100e6);
        uint128 haircut = 3_333_334; // ceil(10e6 * 50e6 / 150e6)

        vm.expectEmit(address(harness));
        emit IPerp.LossSocialized(10e6, haircut, 50e6 - haircut);
        vm.expectEmit(address(harness));
        emit IPerp.MarginTransferred(-10e6, 100e6 - (10e6 - haircut));
        harness.transferMargin(-10e6, users.taker1);
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), 100e6 - (10e6 - haircut));

        assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), 10e6 - haircut, "recipient paid net of haircut");
        SolvencyState memory solvency = harness.solvencyState();
        assertEq(solvency.badDebt, 50e6 - haircut, "haircut extinguished bad debt");
        assertEq(solvency.totalMargin, 100e6 - (10e6 - haircut), "margin debited by paid amount only");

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

    /// @dev Small USDC-atom claims deliberately expose the extra ceiling: combined pays 40, split pays 39.
    /// Both paths begin with recognized debt; there is no claim about ordering before loss recognition.
    function _assertSplitPayouts(bool queue) internal {
        harness.seed(50, 100);
        deal(USDC, address(harness), 100);
        WithdrawalController escrow;
        if (queue) {
            escrow = new WithdrawalController();
            vm.label(address(escrow), "solvencyController");
            escrow.initialize(
                address(harness), WithdrawalConfig({ capacity: 0, refillPerSecond: 0, challengeWindow: 1 days })
            );
            harness.setWithdrawalController(address(escrow));
        }
        uint256 snapshot = vm.snapshotState();
        uint256 combinedPayout = _payoutAgainstReference(60, 100, 50, escrow);
        uint256 combinedRetiredDebt = 50 - harness.solvencyState().badDebt;
        assertEq(combinedPayout, 40);

        assertTrue(vm.revertToState(snapshot));
        uint256 firstPayout = _payoutAgainstReference(7, 100, 50, escrow);
        uint256 splitPayout =
            firstPayout + _payoutAgainstReference(53, 100 - firstPayout, 50 - (7 - firstPayout), escrow);
        SolvencyState memory finalState = harness.solvencyState();
        uint256 splitRetiredDebt = 50 - finalState.badDebt;
        assertEq(splitPayout, 39, "each leg rounds its evolving recognized-debt share upward");
        assertLe(splitPayout, combinedPayout);
        assertGe(splitRetiredDebt, combinedRetiredDebt);
        assertEq(splitPayout + splitRetiredDebt, 60, "gross claim partitions into payment and retired debt");
        assertEq(finalState.totalMargin, 100 - splitPayout);
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), 100 - splitPayout);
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
        assertEq(harness.solvencyState().badDebt, finalState.badDebt, "release does not recognize debt twice");
        assertEq(harness.solvencyState().totalMargin, finalState.totalMargin);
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
        uint256 custodyBefore = SafeTransferLib.balanceOf(USDC, address(harness));
        uint256 claimId = address(escrow) == address(0) ? 0 : escrow.nextClaimId();
        vm.expectEmit(address(harness));
        emit IPerp.LossSocialized(gross, haircut, uint128(debt - haircut));
        vm.expectEmit(address(harness));
        emit IPerp.MarginTransferred(-int128(gross), uint128(margin - payout));
        harness.transferMargin(-int128(gross), users.taker1);
        assertEq(harness.solvencyState().totalMargin, margin - payout);
        assertEq(harness.solvencyState().badDebt, debt - haircut);
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), custodyBefore - payout);
        if (claimId == 0) {
            assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), walletBefore + payout);
        } else {
            (uint128 original, uint128 current, address recipient, uint48 created, ClaimStatus status, bool paused) =
                escrow.claims(claimId);
            assertEq(original, payout);
            assertEq(current, payout);
            assertEq(recipient, users.taker1);
            assertEq(created, block.timestamp);
            assertEq(uint8(status), uint8(ClaimStatus.Pending));
            assertFalse(paused);
            assertEq(SafeTransferLib.balanceOf(USDC, users.taker1), walletBefore);
        }
    }
}
