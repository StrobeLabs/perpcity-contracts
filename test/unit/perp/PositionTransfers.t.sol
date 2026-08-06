// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Events.sol";
import "../../../src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract PositionTransfersTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public makerPos1Id;
    uint256 public taker1PosId;

    address internal operator = makeAddr("OPERATOR");
    address internal recipient = makeAddr("RECIPIENT");

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPos1Id = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function enableTransfers() internal {
        vm.prank(PERP_OWNER);
        perp.setPositionTransfersEnabled(true);
    }

    function disableTransfers() internal {
        vm.prank(PERP_OWNER);
        perp.setPositionTransfersEnabled(false);
    }

    /* ADMIN FLAG */

    function test_positionTransfersEnabled_DefaultsToDisabled() public view {
        assertFalse(perp.positionTransfersEnabled());
    }

    function test_setPositionTransfersEnabled_TogglesFlag() public {
        enableTransfers();
        assertTrue(perp.positionTransfersEnabled());
        disableTransfers();
        assertFalse(perp.positionTransfersEnabled());
    }

    function test_setPositionTransfersEnabled_EmitsEvent() public {
        vm.expectEmit(true, true, true, true, address(perp));
        emit PositionTransfersEnabledSet(true);
        enableTransfers();

        vm.expectEmit(true, true, true, true, address(perp));
        emit PositionTransfersEnabledSet(false);
        disableTransfers();
    }

    function test_setPositionTransfersEnabled_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setPositionTransfersEnabled(true);
    }

    function test_setPositionTransfersEnabled_FollowsOwnershipTransfer() public {
        address newOwner = makeAddr("NEW_OWNER");
        vm.prank(PERP_OWNER);
        perp.transferOwnership(newOwner);

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(PERP_OWNER);
        perp.setPositionTransfersEnabled(true);

        vm.prank(newOwner);
        perp.setPositionTransfersEnabled(true);
        assertTrue(perp.positionTransfersEnabled());
    }

    function test_setPositionTransfersEnabled_DoesNotAffectOwnershipOrAccounting() public {
        Position memory makerPosBefore = position(perp, makerPos1Id);
        Position memory takerPosBefore = position(perp, taker1PosId);

        enableTransfers();
        disableTransfers();

        assertEq(perp.ownerOf(makerPos1Id), MAKER_1_HOLDER);
        assertEq(perp.ownerOf(taker1PosId), TAKER_1_HOLDER);
        assertEq(position(perp, makerPos1Id).margin, makerPosBefore.margin);
        assertEq(position(perp, taker1PosId).margin, takerPosBefore.margin);
    }

    function test_setPositionTransfersEnabled_AffectsOnlyThatMarket() public {
        Perp otherPerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, bytes32("other-salt")
            )
        );
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(otherPerp), MAKER_1_MARGIN);
        uint256 otherPosId = otherPerp.openMaker(maker1Params);
        vm.stopPrank();

        enableTransfers();
        assertFalse(otherPerp.positionTransfersEnabled());

        vm.prank(MAKER_1_HOLDER);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
        assertEq(perp.ownerOf(makerPos1Id), recipient);

        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(MAKER_1_HOLDER);
        otherPerp.transferFrom(MAKER_1_HOLDER, recipient, otherPosId);
    }

    /* TRANSFERS + APPROVALS WHILE DISABLED */

    function test_transferFrom_Reverts_WhileDisabled() public {
        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
    }

    function test_safeTransferFrom_Reverts_WhileDisabled() public {
        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.safeTransferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
    }

    function test_safeTransferFromWithData_Reverts_WhileDisabled() public {
        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.safeTransferFrom(MAKER_1_HOLDER, recipient, makerPos1Id, "data");
    }

    function test_approve_Reverts_WhileDisabled() public {
        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.approve(operator, makerPos1Id);
    }

    function test_setApprovalForAll_Reverts_WhileDisabled() public {
        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.setApprovalForAll(operator, true);
    }

    function test_transferFrom_Reverts_WhileDisabled_ForApprovedOperator() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.approve(operator, makerPos1Id);
        disableTransfers();

        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(operator);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
    }

    function test_transferFrom_Reverts_WhileDisabled_ForApprovedForAllOperator() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.setApprovalForAll(operator, true);
        disableTransfers();

        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(operator);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
    }

    /* TRANSFERS + APPROVALS WHILE ENABLED */

    function test_transferFrom_TransfersWhileEnabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
        assertEq(perp.ownerOf(makerPos1Id), recipient);
    }

    function test_safeTransferFrom_TransfersWhileEnabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.safeTransferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
        assertEq(perp.ownerOf(makerPos1Id), recipient);
    }

    function test_safeTransferFromWithData_TransfersWhileEnabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.safeTransferFrom(MAKER_1_HOLDER, recipient, makerPos1Id, "data");
        assertEq(perp.ownerOf(makerPos1Id), recipient);
    }

    function test_approve_GrantsApprovalWhileEnabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.approve(operator, makerPos1Id);
        assertEq(perp.getApproved(makerPos1Id), operator);

        vm.prank(operator);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
        assertEq(perp.ownerOf(makerPos1Id), recipient);
    }

    function test_setApprovalForAll_GrantsOperatorWhileEnabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.setApprovalForAll(operator, true);
        assertTrue(perp.isApprovedForAll(MAKER_1_HOLDER, operator));

        vm.prank(operator);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
        assertEq(perp.ownerOf(makerPos1Id), recipient);
    }

    function test_transferFrom_WhileEnabled_Reverts_NotOwnerNorApproved() public {
        enableTransfers();
        vm.expectRevert(ERC721.NotOwnerNorApproved.selector);
        vm.prank(operator);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
    }

    function test_setPositionTransfersEnabled_DisablingImmediatelyBlocksTransfers() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);

        disableTransfers();
        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(recipient);
        perp.transferFrom(recipient, MAKER_1_HOLDER, makerPos1Id);
    }

    function test_approvals_PersistButDormantWhileDisabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.approve(operator, makerPos1Id);
        disableTransfers();

        // the stored approval survives the disable but cannot be used
        assertEq(perp.getApproved(makerPos1Id), operator);
        vm.expectRevert(PositionTransfersDisabled.selector);
        vm.prank(operator);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);

        // re-enabling makes the dormant approval active again
        enableTransfers();
        vm.prank(operator);
        perp.transferFrom(MAKER_1_HOLDER, recipient, makerPos1Id);
        assertEq(perp.ownerOf(makerPos1Id), recipient);
    }

    /* POSITION ADJUSTMENT AUTHORIZATION */

    // adding 50e6 keeps the maker above the mock module's 100% initial margin ratio, which the
    // open taker's assumed notional pushes the maker below at its original 100e6 margin
    function adjustMakerMargin(address caller) internal {
        int128 marginDelta = 50e6;
        deal(USDC, caller, uint128(marginDelta));
        vm.startPrank(caller);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPos1Id, marginDelta: marginDelta, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0
            })
        );
        vm.stopPrank();
    }

    function adjustTakerMargin(address caller) internal {
        int128 marginDelta = 1e6;
        deal(USDC, caller, uint128(marginDelta));
        vm.startPrank(caller);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(AdjustTakerParams({posId: taker1PosId, marginDelta: marginDelta, perpDelta: 0, amt1Limit: 0}));
        vm.stopPrank();
    }

    function test_adjustMaker_HolderCanAdjustWhileDisabled() public {
        uint128 marginBefore = position(perp, makerPos1Id).margin;
        adjustMakerMargin(MAKER_1_HOLDER);
        // settlement also credits pending LP fees into margin, so assert the floor rather than equality
        assertGe(position(perp, makerPos1Id).margin, marginBefore + 50e6);
    }

    function test_adjustTaker_HolderCanAdjustWhileDisabled() public {
        uint128 marginBefore = position(perp, taker1PosId).margin;
        adjustTakerMargin(TAKER_1_HOLDER);
        assertEq(position(perp, taker1PosId).margin, marginBefore + 1e6);
    }

    function test_adjustMaker_HolderCanAdjustWhileEnabled() public {
        enableTransfers();
        uint128 marginBefore = position(perp, makerPos1Id).margin;
        adjustMakerMargin(MAKER_1_HOLDER);
        // settlement also credits pending LP fees into margin, so assert the floor rather than equality
        assertGe(position(perp, makerPos1Id).margin, marginBefore + 50e6);
    }

    function test_adjustTaker_HolderCanAdjustWhileEnabled() public {
        enableTransfers();
        uint128 marginBefore = position(perp, taker1PosId).margin;
        adjustTakerMargin(TAKER_1_HOLDER);
        assertEq(position(perp, taker1PosId).margin, marginBefore + 1e6);
    }

    function test_adjustMaker_OperatorCanAdjustWhileEnabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.approve(operator, makerPos1Id);

        uint128 marginBefore = position(perp, makerPos1Id).margin;
        adjustMakerMargin(operator);
        assertGe(position(perp, makerPos1Id).margin, marginBefore + 50e6);
    }

    function test_adjustTaker_OperatorCanAdjustWhileEnabled() public {
        enableTransfers();
        vm.prank(TAKER_1_HOLDER);
        perp.approve(operator, taker1PosId);

        uint128 marginBefore = position(perp, taker1PosId).margin;
        adjustTakerMargin(operator);
        assertEq(position(perp, taker1PosId).margin, marginBefore + 1e6);
    }

    function test_adjustMaker_Reverts_OperatorWhileDisabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.approve(operator, makerPos1Id);
        disableTransfers();

        vm.expectRevert(UnauthorizedCaller.selector);
        vm.prank(operator);
        perp.adjustMaker(
            AdjustMakerParams({posId: makerPos1Id, marginDelta: 1e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );
    }

    function test_adjustTaker_Reverts_OperatorWhileDisabled() public {
        enableTransfers();
        vm.prank(TAKER_1_HOLDER);
        perp.approve(operator, taker1PosId);
        disableTransfers();

        vm.expectRevert(UnauthorizedCaller.selector);
        vm.prank(operator);
        perp.adjustTaker(AdjustTakerParams({posId: taker1PosId, marginDelta: 1e6, perpDelta: 0, amt1Limit: 0}));
    }

    function test_adjustMaker_Reverts_ApprovedForAllOperatorWhileDisabled() public {
        enableTransfers();
        vm.prank(MAKER_1_HOLDER);
        perp.setApprovalForAll(operator, true);
        disableTransfers();

        vm.expectRevert(UnauthorizedCaller.selector);
        vm.prank(operator);
        perp.adjustMaker(
            AdjustMakerParams({posId: makerPos1Id, marginDelta: 1e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );
    }

    function test_adjustMaker_Reverts_UnauthorizedWhileEnabled() public {
        enableTransfers();
        vm.expectRevert(UnauthorizedCaller.selector);
        vm.prank(operator);
        perp.adjustMaker(
            AdjustMakerParams({posId: makerPos1Id, marginDelta: 1e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );
    }

    /* MINT, BURN, LIQUIDATION, BACKSTOP WHILE DISABLED */

    function test_openMaker_MintsWhileDisabled() public {
        assertFalse(perp.positionTransfersEnabled());
        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        uint256 posId = perp.openMaker(maker2Params);
        vm.stopPrank();
        assertEq(perp.ownerOf(posId), MAKER_2_HOLDER);
    }

    function test_adjustTaker_Close_BurnsWhileDisabled() public {
        Position memory takerPos = position(perp, taker1PosId);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker1PosId, marginDelta: 0, perpDelta: -takerPos.delta.amount0(), amt1Limit: MIN_AMT1_OUT
            })
        );

        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        perp.ownerOf(taker1PosId);
    }

    function test_liquidateTaker_BurnsWhileDisabled() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        uint128 perpAmount = int256(position(perp, taker1PosId).delta.amount0()).abs().toUint128();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);

        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        perp.ownerOf(taker1PosId);
    }

    function test_backstopMaker_TransfersOwnershipWhileDisabled() public {
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
        vm.stopPrank();

        assertEq(perp.ownerOf(makerPos1Id), BACKSTOP_RECIPIENT);
        assertFalse(perp.positionTransfersEnabled(), "backstop must not change the transfer flag");
    }

    function test_backstopTaker_TransfersOwnershipWhileDisabled() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopTaker(taker1PosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
        vm.stopPrank();

        assertEq(perp.ownerOf(taker1PosId), BACKSTOP_RECIPIENT);
        assertFalse(perp.positionTransfersEnabled(), "backstop must not change the transfer flag");
    }
}
