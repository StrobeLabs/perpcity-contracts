// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @dev Covers the ownership-lifecycle and authorization checklists of the core ownership model:
/// positionOwner is written at open, preserved by partial adjustments, conversions, and partial
/// liquidations, cleared by full closes and full liquidations, and reassigned only by a successful
/// backstop. Withdrawal and close-proceeds payout assertions live in the AdjustTaker suite;
/// liquidation-proceeds payout direction is asserted here.
contract PlainContractHolder {}

contract PositionOwnershipTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function openMaker1() internal returns (uint256 posId) {
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        posId = perp.openMaker(maker1Params);
        vm.stopPrank();
    }

    function openMaker2() internal returns (uint256 posId) {
        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        posId = perp.openMaker(maker2Params);
        vm.stopPrank();
    }

    function openTaker1() internal returns (uint256 posId) {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        posId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function makeTaker1Liquidatable() internal {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();
    }

    /* OWNERSHIP LIFECYCLE */

    function test_openMaker_RecordsHolderAndEmitsOwnerUpdate() public {
        uint256 expectedPosId = perp.nextPosId();

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(expectedPosId, address(0), MAKER_1_HOLDER);
        uint256 posId = perp.openMaker(maker1Params);
        vm.stopPrank();

        assertEq(posId, expectedPosId);
        assertEq(perp.positionOwner(posId), MAKER_1_HOLDER);
    }

    function test_openTaker_RecordsHolderAndEmitsOwnerUpdate() public {
        openMaker1();
        uint256 expectedPosId = perp.nextPosId();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(expectedPosId, address(0), TAKER_1_HOLDER);
        uint256 posId = perp.openTaker(taker1Params);
        vm.stopPrank();

        assertEq(posId, expectedPosId);
        assertEq(perp.positionOwner(posId), TAKER_1_HOLDER);
    }

    function test_openMaker_Reverts_ZeroAddress() public {
        maker1Params.holder = address(0);
        vm.expectRevert(Errors.ZeroAddress.selector);
        perp.openMaker(maker1Params);
    }

    function test_openTaker_Reverts_ZeroAddress() public {
        openMaker1();
        taker1Params.holder = address(0);
        vm.expectRevert(Errors.ZeroAddress.selector);
        perp.openTaker(taker1Params);
    }

    function test_openMaker_ContractWithoutReceiverCanOwnPositions() public {
        address contractHolder = address(new PlainContractHolder());
        maker1Params.holder = contractHolder;

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 posId = perp.openMaker(maker1Params);
        vm.stopPrank();

        assertEq(perp.positionOwner(posId), contractHolder, "contract without receiver interface owns the position");
    }

    function test_positionIds_MonotonicAndNeverReused() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        // fully close the taker position, freeing no ID for reuse
        int256 closeDelta = -position(perp, takerPosId).delta.amount0();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(takerPosId), address(0), "closed position retains no owner");

        uint256 newPosId = openTaker1();

        assertGt(newPosId, takerPosId, "IDs are monotonically increasing");
        assertEq(perp.positionOwner(takerPosId), address(0), "closed ID is never reused");
        assertEq(perp.positionOwner(newPosId), TAKER_1_HOLDER);
    }

    function test_adjustMaker_Partial_PreservesOwnership() public {
        uint256 makerPosId = openMaker1();
        openMaker2();

        int128 marginDelta = 50e6;
        deal(USDC, MAKER_1_HOLDER, uint128(marginDelta));
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId,
                marginDelta: marginDelta,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
    }

    function test_adjustTaker_Partial_PreservesOwnership() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        int128 marginDelta = 1e6;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: marginDelta,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        assertEq(perp.positionOwner(takerPosId), TAKER_1_HOLDER);
    }

    function test_adjustTaker_FullClose_EmitsOwnerUpdateToZero() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        int256 closeDelta = -position(perp, takerPosId).delta.amount0();
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(takerPosId, TAKER_1_HOLDER, address(0));
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(perp.positionOwner(takerPosId), address(0));
    }

    function test_adjustMaker_ConvertToTaker_PreservesOwnershipAndId() public {
        uint256 makerPosId = openMaker1();
        openMaker2();
        openTaker1();

        skip(1 minutes);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId,
                marginDelta: 0,
                liquidityDelta: -MAKER_1_LIQUIDITY.toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(makerDetails(perp, makerPosId).liquidity, 0, "converted to taker");
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER, "conversion preserves owner and ID");
    }

    function test_liquidateMaker_Partial_PreservesOwnership() public {
        uint256 makerPosId = openMaker1();
        openMaker2();
        openTaker1();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        uint128 liquidityAmount = makerDetails(perp, makerPosId).liquidity / 10;
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPosId, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);

        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER, "partial liquidation preserves ownership");
    }

    function test_liquidateTaker_Full_PaysResidualEquityToOwner() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        updateBeacon(INITIAL_INDEX * 14 / 25);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(23 hours);
        perp.touch();
        PositionPreview memory preview = perp.previewPosition(takerPosId);
        assertTrue(preview.liquidatable, "precondition: position is liquidatable");

        uint256 ownerBalanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint128 perpAmount = int256(position(perp, takerPosId).delta.amount0()).abs().toUint128();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);

        assertEq(perp.solvencyState().badDebt, 0, "scenario must close with residual equity");
        assertGt(USDC.balanceOf(TAKER_1_HOLDER), ownerBalanceBefore, "residual equity paid to the recorded owner");
    }

    function test_liquidateTaker_Full_EmitsOwnerUpdateToZero() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        updateBeacon(INITIAL_INDEX * 14 / 25);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        uint128 perpAmount = int256(position(perp, takerPosId).delta.amount0()).abs().toUint128();
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(takerPosId, TAKER_1_HOLDER, address(0));
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);

        assertEq(perp.positionOwner(takerPosId), address(0), "full liquidation clears ownership");
    }

    /* AUTHORIZATION */

    function test_adjustMaker_Reverts_UnauthorizedCaller_NotExactOwner() public {
        uint256 makerPosId = openMaker1();

        vm.prank(MAKER_1_OPENER); // the opener funded the position but is not its owner
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER, "failed adjustment leaves ownership unchanged");
    }

    function test_adjustTaker_Reverts_UnauthorizedCaller_NotExactOwner() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        vm.prank(TAKER_1_OPENER);
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(takerPosId), TAKER_1_HOLDER, "failed adjustment leaves ownership unchanged");
    }

    function test_adjustMaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: 999, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustTaker_Reverts_PositionDoesNotExist() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        // a fully closed position reports nonexistence, not an authorization failure
        int256 closeDelta = -position(perp, takerPosId).delta.amount0();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        vm.prank(TAKER_1_HOLDER);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_backstopTaker_Reassignment_MovesAdjustAuthority() public {
        openMaker1();
        uint256 takerPosId = openTaker1();
        makeTaker1Liquidatable();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(takerPosId, TAKER_1_HOLDER, BACKSTOP_RECIPIENT);
        perp.backstopTaker(takerPosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();

        // the former owner has no residual authority
        vm.prank(TAKER_1_HOLDER);
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        // the recipient is the new adjust authority
        int128 marginDelta = 1e6;
        deal(USDC, BACKSTOP_RECIPIENT, uint128(marginDelta));
        vm.startPrank(BACKSTOP_RECIPIENT);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: marginDelta,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        assertEq(perp.positionOwner(takerPosId), BACKSTOP_RECIPIENT);
    }

    function test_failedBackstop_LeavesOwnershipUnchanged() public {
        openMaker1();
        uint256 takerPosId = openTaker1();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopTaker(takerPosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();

        assertEq(perp.positionOwner(takerPosId), TAKER_1_HOLDER, "failed backstop leaves ownership unchanged");
    }
}
