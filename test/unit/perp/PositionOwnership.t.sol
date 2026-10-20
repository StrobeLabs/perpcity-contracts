// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

/// @dev Covers the ownership-lifecycle and authorization checklists of the core ownership model:
/// positionOwner is written at open, preserved by partial adjustments, conversions, and partial
/// liquidations, cleared by full closes and full liquidations, and reassigned only by a successful
/// backstop. Withdrawal and close-proceeds payout assertions live in the AdjustTaker suite;
/// liquidation-proceeds payout direction is asserted here.
contract PlainContractHolder {}

contract PositionOwnershipTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    function makeTaker1Liquidatable() internal {
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);
    }

    /* OWNERSHIP LIFECYCLE */

    function test_openMaker_Reverts_ZeroAddress() public {
        OpenMakerParams memory params = maker1Params();
        params.holder = address(0);
        vm.expectRevert(Errors.ZeroAddress.selector);
        perp.openMaker(params);
    }

    function test_openTaker_Reverts_ZeroAddress() public {
        openMaker1();
        OpenTakerParams memory params = taker1Params();
        params.holder = address(0);
        vm.expectRevert(Errors.ZeroAddress.selector);
        perp.openTaker(params);
    }

    function test_openMaker_RecordsHolderAndEmitsOwnerUpdate() public {
        uint256 expectedPosId = perp.nextPosId();

        deal(USDC, users.maker2, MAKER_1_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(expectedPosId, address(0), users.maker1);
        vm.prank(users.maker2);
        uint256 posId = perp.openMaker(maker1Params());

        assertEq(posId, expectedPosId);
        assertEq(perp.positionOwner(posId), users.maker1);
    }

    function test_openTaker_RecordsHolderAndEmitsOwnerUpdate() public {
        openMaker1();
        uint256 expectedPosId = perp.nextPosId();

        deal(USDC, users.taker2, TAKER_1_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(expectedPosId, address(0), users.taker1);
        vm.prank(users.taker2);
        uint256 posId = perp.openTaker(taker1Params());

        assertEq(posId, expectedPosId);
        assertEq(perp.positionOwner(posId), users.taker1);
    }

    function test_openMaker_ContractWithoutReceiverCanOwnPositions() public {
        address contractHolder = address(new PlainContractHolder());
        OpenMakerParams memory params = maker1Params();
        params.holder = contractHolder;

        deal(USDC, users.maker1, MAKER_1_MARGIN);
        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(params);

        assertEq(perp.positionOwner(posId), contractHolder, "contract without receiver interface owns the position");
    }

    function test_positionIds_MonotonicAndNeverReused() public {
        openMaker1();
        openTaker1();

        // fully close the taker position, freeing no ID for reuse
        int256 closeDelta = -position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(posIds.taker1), address(0), "closed position retains no owner");

        uint256 newPosId = openTaker(taker1Params());

        assertGt(newPosId, posIds.taker1, "IDs are monotonically increasing");
        assertEq(perp.positionOwner(posIds.taker1), address(0), "closed ID is never reused");
        assertEq(perp.positionOwner(newPosId), users.taker1);
    }

    function test_adjustMaker_Partial_PreservesOwnership() public {
        openMaker1();
        openMaker2();

        int128 marginDelta = 50e6;
        deal(USDC, users.maker1, uint128(marginDelta));
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, marginDelta));

        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
    }

    function test_adjustTaker_Partial_PreservesOwnership() public {
        openMaker1();
        openTaker1();

        int128 marginDelta = 1e6;
        deal(USDC, users.taker1, uint128(marginDelta));
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, marginDelta));

        assertEq(perp.positionOwner(posIds.taker1), users.taker1);
    }

    function test_adjustTaker_FullClose_EmitsOwnerUpdateToZero() public {
        openMaker1();
        openTaker1();

        int256 closeDelta = -position(perp, posIds.taker1).delta.amount0();
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posIds.taker1, users.taker1, address(0));
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(perp.positionOwner(posIds.taker1), address(0));
    }

    function test_adjustMaker_ConvertToTaker_PreservesOwnershipAndId() public {
        openMaker1();
        openMaker2();
        openTaker1();

        skip(1 minutes);
        vm.prank(users.maker1);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posIds.maker1,
                marginDelta: 0,
                liquidityDelta: -MAKER_1_LIQUIDITY.toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(makerDetails(perp, posIds.maker1).liquidity, 0, "converted to taker");
        assertEq(perp.positionOwner(posIds.maker1), users.maker1, "conversion preserves owner and ID");
    }

    function test_liquidateMaker_Partial_PreservesOwnership() public {
        openMaker1();
        openMaker2();
        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);

        uint128 liquidityAmount = makerDetails(perp, posIds.maker1).liquidity / 10;
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, liquidityAmount);

        assertEq(perp.positionOwner(posIds.maker1), users.maker1, "partial liquidation preserves ownership");
    }

    function test_liquidateTaker_Full_PaysResidualEquityToOwner() public {
        openMaker1();
        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 14 / 25, 1 days);

        uint256 ownerBalanceBefore = USDC.balanceOf(users.taker1);
        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        assertEq(perp.solvencyState().badDebt, 0, "scenario must close with residual equity");
        assertGt(USDC.balanceOf(users.taker1), ownerBalanceBefore, "residual equity paid to the recorded owner");
    }

    function test_liquidateTaker_Full_EmitsOwnerUpdateToZero() public {
        openMaker1();
        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 14 / 25, 1 days);

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posIds.taker1, users.taker1, address(0));
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        assertEq(perp.positionOwner(posIds.taker1), address(0), "full liquidation clears ownership");
    }

    /* AUTHORIZATION */

    function test_adjustMaker_Reverts_UnauthorizedCaller_NotExactOwner() public {
        deal(USDC, users.maker2, MAKER_1_MARGIN);
        vm.prank(users.maker2);
        uint256 makerPosId = perp.openMaker(maker1Params());

        vm.prank(users.maker2); // the opener funded the position but is not its owner
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.adjustMaker(makerMarginParams(makerPosId, 0));
        assertEq(perp.positionOwner(makerPosId), users.maker1, "failed adjustment leaves ownership unchanged");
    }

    function test_adjustTaker_Reverts_UnauthorizedCaller_NotExactOwner() public {
        openMaker1();
        deal(USDC, users.taker2, TAKER_1_MARGIN);
        vm.prank(users.taker2);
        uint256 takerPosId = perp.openTaker(taker1Params());

        vm.prank(users.taker2);
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.adjustTaker(takerMarginParams(takerPosId, 0));
        assertEq(perp.positionOwner(takerPosId), users.taker1, "failed adjustment leaves ownership unchanged");
    }

    function test_adjustMaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.adjustMaker(makerMarginParams(999, 0));
    }

    function test_adjustTaker_Reverts_PositionDoesNotExist() public {
        openMaker1();
        openTaker1();

        // a fully closed position reports nonexistence, not an authorization failure
        int256 closeDelta = -position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        vm.prank(users.taker1);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 0));
    }

    function test_backstopTaker_Reassignment_MovesAdjustAuthority() public {
        openMaker1();
        openTaker1();
        makeTaker1Liquidatable();

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posIds.taker1, users.taker1, users.positionRecipient);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);

        // the former owner has no residual authority
        vm.prank(users.taker1);
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 0));

        // the recipient is the new adjust authority
        int128 marginDelta = 1e6;
        deal(USDC, users.positionRecipient, uint128(marginDelta));
        vm.prank(users.positionRecipient);
        perp.adjustTaker(takerMarginParams(posIds.taker1, marginDelta));

        assertEq(perp.positionOwner(posIds.taker1), users.positionRecipient);
    }

    function test_backstopTaker_Reverts_LeavesOwnershipUnchanged() public {
        openMaker1();
        openTaker1();

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);

        assertEq(perp.positionOwner(posIds.taker1), users.taker1, "failed backstop leaves ownership unchanged");
    }
}
