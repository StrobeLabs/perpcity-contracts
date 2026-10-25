// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    BalanceDelta,
    Cumulatives,
    FeeFund,
    FundingState,
    Position,
    PositionPreview,
    SolvencyState,
    Taker
} from "src/libraries/Structs.sol";
import { Base } from "./../../Base.sol";
import { SettableMarginRatios } from "./../../mocks/MarginRatios.sol";
import { TakerActionExpected } from "./../../utils/TakerActionExpected.sol";

contract BackstopTakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    // with the raised taker init and liquidation ratios, puts taker1 below backstop health, so the restoration
    // threshold sits at the liquidation ratio
    uint24 internal constant RAISED_TAKER_BACKSTOP_RATIO = 0.5e6;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();
    }

    // Reverts

    function test_backstopTaker_Reverts_DeadlineExpired() public {
        expectRevert_DeadlineExpired(
            users.backstopper,
            abi.encodeCall(perp.backstopTaker, (posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, 0))
        );
    }

    function test_backstopTaker_Reverts_NonTakerPosition() public {
        expectRevert_NonTakerPosition(
            users.backstopper,
            abi.encodeCall(perp.backstopTaker, (posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER))
        );
    }

    function test_backstopTaker_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(
            users.backstopper,
            abi.encodeCall(
                perp.backstopTaker, (posIds.taker1 + 1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER)
            )
        );
    }

    function test_backstopTaker_Reverts_ZeroAddress() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, address(0), EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_MarginTooHigh() public {
        expectRevert_MarginTooHigh(
            users.backstopper,
            abi.encodeCall(
                perp.backstopTaker,
                (posIds.taker1, uint128(type(int128).max) + 1, users.positionRecipient, EXPIRE_AFTER)
            )
        );
    }

    // Given a valid taker and recipient, eligibility is strict and restoration is inclusive.
    function test_backstopTaker_Reverts_HealthEqualsBackstopRatio() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        PositionPreview memory preview = perp.previewPosition(posIds.taker1);
        uint24 health = uint24(uint256(preview.equity).fullMulDiv(E6, preview.value));
        ratios.setTakerMarginRatios(health + 2, health + 1, health);
        assertFalse(perp.previewPosition(posIds.taker1).backstoppable);

        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_OneAtomBelowRestorationThreshold() public {
        (uint128 deposit,) = _restorationDeposit();
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, deposit - 1, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_NegativeSettledMarginAfterDeposit() public {
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 2 weeks);
        int256 settled = perp.previewPosition(posIds.taker1).settledMargin;
        assertLt(settled, 0);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, uint256(-settled).toUint128() - 1, users.positionRecipient, EXPIRE_AFTER);
    }

    // Happy paths

    function test_backstopTaker_AtRestorationThreshold() public {
        (uint128 deposit, uint256 required) = _restorationDeposit();
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, deposit, users.positionRecipient, EXPIRE_AFTER);
        PositionPreview memory afterPreview = perp.previewPosition(posIds.taker1);
        assertEq(afterPreview.equity, int256(required));
        assertGt(afterPreview.nominalLiqFee, 0);
        assertTrue(afterPreview.liquidatable, "raw restoration does not reserve the prospective liquidation fee");
        assertFalse(afterPreview.backstoppable);
        uint128 amount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, amount);
        assertEq(perp.positionOwner(posIds.taker1), address(0));
    }

    function test_backstopTaker_Long() public {
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
        _assertBackstop(users.taker1, posIds.taker1);
    }

    function test_backstopTaker_Short() public {
        openTaker2();
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 days);
        _assertBackstop(users.taker2, posIds.taker2);
    }

    function test_backstopTaker_SelfRecipientPreservesOwnership() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);

        expectNoOwnerUpdate(perp);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.taker1, EXPIRE_AFTER);

        assertEq(perp.positionOwner(posIds.taker1), users.taker1, "owner changed on self-recipient backstop");
    }

    // Helpers

    function _restorationDeposit() internal returns (uint128 deposit, uint256 required) {
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setTakerMarginRatios(RAISED_TAKER_INIT_RATIO, RAISED_TAKER_LIQ_RATIO, RAISED_TAKER_BACKSTOP_RATIO);
        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        required = pv.value.fullMulDivUp(RAISED_TAKER_LIQ_RATIO, E6);
        deposit = uint128(required - uint256(pv.equity));
    }

    function _assertBackstop(address oldHolder, uint256 posId) internal {
        Position memory before = perp.positions(posId);
        Cumulatives memory cumls = perp.cumulatives();
        (int256 funding, uint256 utilization, uint256 reserve) =
            TakerActionExpected.settlement(before, perp.takerDetails(posId), cumls);
        assertGt(utilization, 0, "fixture settles utilization");
        assertEq(perp.solvencyState().badDebt, 0, "fixture has no reserve haircut");
        uint128 expectedMargin = uint128(
            uint256(int256(uint256(before.margin)) - funding - int256(utilization) + int256(uint256(BACKSTOP_MARGIN)))
        );
        FundingState memory fundingBefore = perp.fundingState();
        SolvencyState memory solvencyBefore = perp.solvencyState();
        FeeFund memory fundBefore = perp.feeFund();
        bytes memory oiBefore = abi.encode(perp.openInterest());
        bytes memory economicBefore = abi.encode(perp.capacity(), perp.utilizationBand());
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();
        (int24 tickBefore, uint160 sqrtBefore, uint256 priceBefore, uint128 liquidityBefore) = perp.poolState();
        uint256 payerBefore = USDC.balanceOf(users.backstopper);
        uint256 recipientBefore = USDC.balanceOf(users.positionRecipient);
        uint256 oldHolderBefore = USDC.balanceOf(oldHolder);
        uint256 perpBefore = USDC.balanceOf(address(perp));

        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(int128(BACKSTOP_MARGIN), solvencyBefore.totalMargin + BACKSTOP_MARGIN);
        if (reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRealized(posId, reserve, 0, reserve);
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRemovedFromMargin(
                reserve,
                solvencyBefore.totalMargin + BACKSTOP_MARGIN - uint128(reserve)
            );
        }
        vm.expectEmit(address(perp));
        emit IPerp.TakerBackstopped(
            posId,
            BACKSTOP_MARGIN,
            users.positionRecipient,
            funding,
            utilization,
            before.delta,
            expectedMargin,
            cumls.fundingX96
        );
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posId, oldHolder, users.positionRecipient);
        vm.prank(users.backstopper);
        perp.backstopTaker(posId, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);

        Position memory actual = perp.positions(posId);
        assertEq(actual.margin, expectedMargin);
        assertEq(BalanceDelta.unwrap(actual.delta), BalanceDelta.unwrap(before.delta));
        assertEq(actual.lastCumlFundingX96, cumls.fundingX96);
        assertEq(perp.positionOwner(posId), users.positionRecipient);
        Taker memory taker = perp.takerDetails(posId);
        assertEq(
            taker.lastUtilPaymentsX96,
            before.delta.amount0() > 0 ? cumls.longUtilPaymentsX96 : cumls.shortUtilPaymentsX96
        );
        assertEq(
            taker.lastReserveUtilPaymentsX96,
            before.delta.amount0() > 0 ? cumls.longReserveUtilPaymentsX96 : cumls.shortReserveUtilPaymentsX96
        );
        assertEq(USDC.balanceOf(users.backstopper), payerBefore - BACKSTOP_MARGIN);
        assertEq(USDC.balanceOf(users.positionRecipient), recipientBefore);
        assertEq(USDC.balanceOf(oldHolder), oldHolderBefore);
        assertEq(USDC.balanceOf(address(perp)), perpBefore + BACKSTOP_MARGIN);
        assertEq(abi.encode(perp.openInterest()), oiBefore);
        assertEq(abi.encode(perp.capacity(), perp.utilizationBand()), economicBefore);
        assertEq(abi.encode(perp.fundingState()), abi.encode(fundingBefore));
        assertEq(perp.solvencyState().totalMargin, solvencyBefore.totalMargin + BACKSTOP_MARGIN - reserve);
        assertEq(perp.solvencyState().badDebt, 0);
        assertEq(perp.feeFund().protocolFees, fundBefore.protocolFees);
        assertEq(perp.feeFund().creatorFees, fundBefore.creatorFees);
        assertEq(perp.feeFund().insurance, fundBefore.insurance + reserve);
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore);
        assertEq(shortCloseAfter, shortCloseBefore);
        (int24 tickAfter, uint160 sqrtAfter, uint256 priceAfter, uint128 liquidityAfter) = perp.poolState();
        assertEq(
            abi.encode(tickAfter, sqrtAfter, priceAfter, liquidityAfter),
            abi.encode(tickBefore, sqrtBefore, priceBefore, liquidityBefore)
        );
        PositionPreview memory afterPreview = perp.previewPosition(posId);
        assertEq(afterPreview.pendingFunding, 0);
        assertEq(afterPreview.pendingUtil, 0);
        assertEq(afterPreview.pendingReserveUtil, 0);
    }
}
