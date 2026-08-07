// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test, stdError} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {Env, PerpStorage, SolvencyState} from "../../../src/libraries/Structs.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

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
        Env memory env;
        PerpLogic.transferMargin(s, env, marginDelta, to);
    }
}

contract TransferMarginSolvencyTest is Test {
    address internal constant RECIPIENT = address(0xBEEF);

    TransferMarginSolvencyHarness internal harness;

    function setUp() public {
        deployCodeTo("TestnetUSDC.sol", abi.encode(address(this)), USDC);
        harness = new TransferMarginSolvencyHarness();
    }

    function test_transferMargin_DepositAddsFullAmount() public {
        harness.seed(0, 100e6);
        deal(USDC, address(this), 25e6);
        SafeTransferLib.safeApprove(USDC, address(harness), 25e6);

        harness.transferMargin(25e6, address(0));

        assertEq(harness.solvencyState().totalMargin, 125e6);
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), 25e6);
    }

    function test_transferMargin_WithdrawalNoBadDebt_DebitsFullAmount() public {
        harness.seed(0, 100e6);
        deal(USDC, address(harness), 100e6);

        harness.transferMargin(-25e6, RECIPIENT);

        assertEq(SafeTransferLib.balanceOf(USDC, RECIPIENT), 25e6, "no haircut without bad debt");
        assertEq(harness.solvencyState().totalMargin, 75e6);
    }

    /// @dev M-06 regression: while bad debt exists, a withdrawal pays the post-haircut amount, so
    /// `totalMargin` must be debited only by the USDC actually paid out. Pre-fix, the full requested
    /// amount was subtracted even though the haircut cash stayed in the pool, systematically
    /// deflating the loss-socialization denominator toward the M-05 underflow state.
    function test_transferMargin_WithdrawalWithBadDebt_DebitsOnlyPaidAmount() public {
        harness.seed(50e6, 100e6); // debt/(margin+debt) = 1/3: withdrawals are haircut a third
        deal(USDC, address(harness), 100e6);

        harness.transferMargin(-10e6, RECIPIENT);

        uint256 haircut = 3333334; // ceil(10e6 * 50e6 / 150e6)
        assertEq(SafeTransferLib.balanceOf(USDC, RECIPIENT), 10e6 - haircut, "recipient paid net of haircut");
        SolvencyState memory solvency = harness.solvencyState();
        assertEq(solvency.badDebt, 50e6 - haircut, "haircut extinguished bad debt");
        assertEq(solvency.totalMargin, 100e6 - (10e6 - haircut), "margin debited by paid amount only");

        // conservation: requested amount = paid out + bad debt extinguished
        assertEq(uint256(10e6), (10e6 - haircut) + (50e6 - solvency.badDebt));
    }

    /// @dev The payout debit stays checked: if tracked margin cannot cover the paid amount, the
    /// withdrawal reverts instead of wrapping the socialization denominator.
    function test_transferMargin_RevertsWhenPayoutExceedsTrackedMargin() public {
        harness.seed(0, 10e6); // no bad debt, so the full request would be paid
        deal(USDC, address(harness), 100e6);

        vm.expectRevert(stdError.arithmeticError);
        harness.transferMargin(-11e6, RECIPIENT);
    }
}
