// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {stdError} from "forge-std/Test.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import {Defaults} from "../../utils/Defaults.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {PerpStorage, SolvencyState} from "src/libraries/Structs.sol";
import {USDC} from "src/libraries/Constants.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerp} from "src/interfaces/IPerp.sol";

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

    // Reverts

    function test_transferMargin_RevertsWhenPayoutExceedsTrackedMargin() public {
        harness.seed(0, 10e6);
        deal(USDC, address(harness), 100e6);

        vm.expectRevert(stdError.arithmeticError);
        harness.transferMargin(-11e6, users.taker1);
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
        uint128 haircut = 3333334; // ceil(10e6 * 50e6 / 150e6)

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
}
