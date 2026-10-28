// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { Assertions } from "../../utils/Assertions.sol";

import { IPerp } from "src/interfaces/IPerp.sol";
import { USDC } from "src/libraries/Constants.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import { PerpStorage, SolvencyState, FeeFund } from "src/libraries/Structs.sol";
import { Defaults } from "./../../utils/Defaults.sol";
// Compiles the token artifact loaded by deployCodeTo.
import { TestnetUSDC } from "./../../utils/TestnetUSDC.sol"; // solhint-disable-line no-unused-import

/// @dev Exposes donation accounting over a controllable PerpStorage so external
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

    function solvencyState() external view returns (SolvencyState memory) {
        return s.solvencyState;
    }

    function feeFund() external view returns (FeeFund memory) {
        return s.feeFund;
    }
}

/// @dev donate repays debt before crediting insurance; entry guards live in Donate.t.sol.
/// This suite owns recapitalization arithmetic; action suites do not repeat the branch matrix.
contract DonateSolvencyTest is Defaults, Assertions {
    uint128 internal constant INITIAL_BAD_DEBT = 50e6;
    uint128 internal constant INITIAL_TOTAL_MARGIN = 100e6;

    DonateSolvencyHarness internal harness;

    function setUp() public {
        createUsers();
        deployCodeTo("TestnetUSDC.sol", abi.encode(users.owner), USDC);
        harness = new DonateSolvencyHarness();
        harness.seed(INITIAL_BAD_DEBT, INITIAL_TOTAL_MARGIN, 0);
        deal(USDC, address(harness), INITIAL_TOTAL_MARGIN);
    }

    // Happy paths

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

    // Helpers

    function _donate(uint128 amount) internal {
        deal(USDC, users.donor, amount);
        vm.startPrank(users.donor);
        SafeTransferLib.safeApprove(USDC, address(harness), amount);
        vm.expectEmit(address(harness));
        emit IPerp.Donated(
            users.donor,
            amount,
            amount < INITIAL_BAD_DEBT ? INITIAL_BAD_DEBT - amount : 0,
            uint80(amount > INITIAL_BAD_DEBT ? amount - INITIAL_BAD_DEBT : 0)
        );
        harness.donate(amount);
        vm.stopPrank();
        assertEq(SafeTransferLib.balanceOf(USDC, users.donor), 0);
    }

    function _assertAccounting(uint128 badDebt, uint128 totalMargin, uint80 insurance, uint256 balance) internal view {
        SolvencyState memory solvency = harness.solvencyState();
        assertEq(solvency, SolvencyState(badDebt, totalMargin));
        assertEq(harness.feeFund().insurance, insurance, "insurance");
        assertEq(SafeTransferLib.balanceOf(USDC, address(harness)), balance, "USDC balance");
    }
}
