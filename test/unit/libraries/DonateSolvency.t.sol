// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {Env, PerpStorage, SolvencyState, FeeFund} from "../../../src/libraries/Structs.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

/// @dev Exposes donation and withdrawal accounting over a controllable PerpStorage so external
/// recapitalization can be tested independently of position and liquidation setup.
contract DonateSolvencyHarness {
    PerpStorage internal s;

    function seed(uint128 badDebt_, uint128 totalMargin_, uint80 insurance_) external {
        s.tvlCap = type(uint256).max;
        s.solvencyState.badDebt = badDebt_;
        s.solvencyState.totalMargin = totalMargin_;
        s.feeFund.insurance = insurance_;
    }

    function donate(uint128 amount) external {
        PerpLogic.donate(s, amount);
    }

    function withdraw(uint128 amount, address recipient) external {
        Env memory env;
        PerpLogic.transferMargin(s, env, -int128(amount), recipient);
    }

    function solvencyState() external view returns (SolvencyState memory) {
        return s.solvencyState;
    }

    function feeFund() external view returns (FeeFund memory) {
        return s.feeFund;
    }
}

contract DonateSolvencyTest is Test {
    uint128 internal constant INITIAL_BAD_DEBT = 50e6;
    uint128 internal constant INITIAL_TOTAL_MARGIN = 100e6;
    address internal constant DONOR = address(0xD0A0);
    address internal constant WINNER = address(0xBEEF);

    DonateSolvencyHarness internal harness;

    function setUp() public {
        deployCodeTo("TestnetUSDC.sol", abi.encode(address(this)), USDC);
        harness = new DonateSolvencyHarness();
        harness.seed(INITIAL_BAD_DEBT, INITIAL_TOTAL_MARGIN, 0);
        deal(USDC, address(harness), INITIAL_TOTAL_MARGIN);
    }

    function test_donate_BelowBadDebtCreditsRepaidAmountToTotalMargin() public {
        _donate(20e6);

        _assertAccounting(30e6, 120e6, 0, 120e6);
        assertEq(
            uint256(harness.solvencyState().totalMargin) + harness.solvencyState().badDebt,
            uint256(INITIAL_TOTAL_MARGIN) + INITIAL_BAD_DEBT,
            "active claim base conserved"
        );
    }

    function test_donate_EqualToBadDebtFullyRestoresTotalMargin() public {
        _donate(INITIAL_BAD_DEBT);

        _assertAccounting(0, 150e6, 0, 150e6);
    }

    function test_donate_AboveBadDebtCreditsOnlyExcessToInsurance() public {
        _donate(70e6);

        _assertAccounting(0, 150e6, 20e6, 170e6);
        assertEq(
            uint256(harness.solvencyState().totalMargin) + harness.feeFund().insurance,
            SafeTransferLib.balanceOf(USDC, address(harness)),
            "active and reserve buckets match collateral"
        );
    }

    function test_donate_FullyRecapitalizedClaimCanWithdraw() public {
        _donate(INITIAL_BAD_DEBT);

        harness.withdraw(150e6, WINNER);

        _assertAccounting(0, 0, 0, 0);
        assertEq(SafeTransferLib.balanceOf(USDC, WINNER), 150e6, "restored claim paid in full");
    }

    function _donate(uint128 amount) internal {
        deal(USDC, DONOR, amount);
        vm.startPrank(DONOR);
        SafeTransferLib.safeApprove(USDC, address(harness), amount);
        harness.donate(amount);
        vm.stopPrank();
    }

    function _assertAccounting(uint128 badDebt, uint128 totalMargin, uint80 insurance, uint256 balance) internal view {
        SolvencyState memory solvency = harness.solvencyState();
        assertEq(solvency.badDebt, badDebt, "bad debt");
        assertEq(solvency.totalMargin, totalMargin, "total margin");
        assertEq(harness.feeFund().insurance, insurance, "insurance");
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), balance, "USDC balance");
    }
}
