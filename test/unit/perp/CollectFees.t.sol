// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract CollectFeesTest is Base {
    using SafeTransferLib for address;

    Perp public perp;
    uint256 public uncollectedCreatorFees;
    uint256 public uncollectedProtocolFees;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        FeeFund memory feeFund = perp.feeFund();
        uncollectedCreatorFees = feeFund.creatorFees;
        uncollectedProtocolFees = feeFund.protocolFees;
    }

    function test_collectCreatorFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(FEE_RECIPIENT);

        vm.prank(PERP_OWNER);
        perp.collectCreatorFees(FEE_RECIPIENT);

        assertEq(USDC.balanceOf(FEE_RECIPIENT), feeRecipientBalanceBefore + uncollectedCreatorFees);
        uint80 creatorFeesAfter = perp.feeFund().creatorFees;
        assertEq(creatorFeesAfter, 0);
    }

    function test_collectCreatorFees_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.collectCreatorFees(FEE_RECIPIENT);
    }

    function test_collectProtocolFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(FEE_RECIPIENT);

        vm.prank(CORE_OWNER);
        perp.collectProtocolFees(FEE_RECIPIENT);

        assertEq(USDC.balanceOf(FEE_RECIPIENT), feeRecipientBalanceBefore + uncollectedProtocolFees);
        uint80 protocolFeesAfter = perp.feeFund().protocolFees;
        assertEq(protocolFeesAfter, 0);
    }

    function test_collectProtocolFees_Reverts_UnauthorizedCaller() public {
        vm.expectRevert(UnauthorizedCaller.selector);
        perp.collectProtocolFees(FEE_RECIPIENT);
    }
}
