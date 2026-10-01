// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

contract CollectSurplusTest is Base {
    using SafeTransferLib for address;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function test_collectSurplus_transfersOnlySurplus() public {
        uint256 balanceBefore = USDC.balanceOf(address(perp));
        uint256 accountedBefore = perp.accountedTvl();
        SolvencyState memory solvencyBefore = perp.solvencyState();
        FeeFund memory feesBefore = perp.feeFund();

        uint256 gifted = 1_000e6;
        deal(USDC, address(perp), balanceBefore + gifted);
        uint256 cap = USDC.balanceOf(address(perp)) - accountedBefore;

        address recipient = makeAddr("recipient");
        vm.prank(address(marketGovernor));
        uint256 amount = perp.collectSurplus(recipient);

        assertEq(amount, cap);
        assertLe(amount, cap);
        assertEq(USDC.balanceOf(address(perp)), balanceBefore + gifted - amount);
        assertEq(perp.accountedTvl(), accountedBefore);
        assertEq(perp.solvencyState().totalMargin, solvencyBefore.totalMargin);
        assertEq(perp.solvencyState().badDebt, solvencyBefore.badDebt);
        FeeFund memory feesAfter = perp.feeFund();
        assertEq(feesAfter.insurance, feesBefore.insurance);
        assertEq(feesAfter.creatorFees, feesBefore.creatorFees);
        assertEq(feesAfter.protocolFees, feesBefore.protocolFees);

        vm.prank(address(marketGovernor));
        assertEq(perp.collectSurplus(recipient), 0);
    }
}
