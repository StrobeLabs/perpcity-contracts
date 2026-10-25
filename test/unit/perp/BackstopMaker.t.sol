// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { Cumulatives, Maker, MakerFunding, Position, PositionPreview } from "src/libraries/Structs.sol";
import { Base } from "./../../Base.sol";
import { SettableMarginRatios } from "./../../mocks/MarginRatios.sol";
import { PerpMock } from "./../../mocks/PerpMock.sol";

contract BackstopMakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    struct BackstopSnapshot {
        Position position;
        Maker maker;
        PositionPreview preview;
        Cumulatives cumls;
        MakerFunding checkpoint;
        uint256 lpCheckpoint;
        uint256 payerBalance;
        uint256 perpBalance;
        uint128 totalMargin;
        bytes marketState;
        bytes poolState;
    }

    modifier whenBackstoppableMaker() {
        openTaker1();
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);
        assertTrue(perp.previewPosition(posIds.maker1).backstoppable, "fixture must pass the eligibility gate");
        _;
    }

    function setUp() public override {
        super.setUp();
        upgradeToPerpMock(perp);
        openMaker1();
    }

    // Reverts

    // Entry validation: later leaves keep the deadline, margin input, position and recipient valid.
    function test_backstopMaker_Reverts_DeadlineExpired() public {
        expectRevert_DeadlineExpired(
            users.backstopper,
            abi.encodeCall(perp.backstopMaker, (posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, 0))
        );
    }

    function test_backstopMaker_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(
            users.backstopper,
            abi.encodeCall(
                perp.backstopMaker, (posIds.maker1 + 1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER)
            )
        );
    }

    function test_backstopMaker_Reverts_NonMakerPosition() public {
        openTaker1();
        expectRevert_NonMakerPosition(
            users.backstopper,
            abi.encodeCall(perp.backstopMaker, (posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER))
        );
    }

    function test_backstopMaker_Reverts_ZeroAddress() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, address(0), EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_MarginTooHigh() public {
        expectRevert_MarginTooHigh(
            users.backstopper,
            abi.encodeCall(
                perp.backstopMaker,
                (posIds.maker1, uint128(type(int128).max) + 1, users.positionRecipient, EXPIRE_AFTER)
            )
        );
    }

    // A valid maker must be strictly below backstop health, then reach liquidation health after the deposit.
    function test_backstopMaker_Reverts_AtBackstopThreshold() public {
        PositionPreview memory before = perp.previewPosition(posIds.maker1);
        uint24 health = uint24(uint256(before.equity).fullMulDiv(E6, before.value));
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setMakerMarginRatios(health + 2, health + 1, health);

        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_OneAtomBelowRestorationThreshold() public whenBackstoppableMaker {
        uint128 minimumDeposit = _minimumRestorationDeposit();
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, minimumDeposit - 1, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_NegativeSettledMarginAfterDeposit() public {
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 days);
        openTaker1();
        skip(2 weeks);
        int256 settled = perp.previewPosition(posIds.maker1).settledMargin;
        assertLt(settled, 0);
        uint128 deposit = uint256(-settled).toUint128() - 1;
        vm.expectRevert(SafeCastLib.Overflow.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, deposit, users.positionRecipient, EXPIRE_AFTER);
    }

    // Happy paths

    function test_backstopMaker_AtRestorationThreshold() public whenBackstoppableMaker {
        uint128 minimumDeposit = _minimumRestorationDeposit();
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, minimumDeposit, users.positionRecipient, EXPIRE_AFTER);

        PositionPreview memory afterPv = perp.previewPosition(posIds.maker1);
        (, uint24 liquidationRatio,) = marginRatios.makerMarginRatios();
        assertGe(uint256(afterPv.equity).fullMulDiv(E6, afterPv.value), liquidationRatio);
        assertLt(uint256(afterPv.equity - 1).fullMulDiv(E6, afterPv.value), liquidationRatio);
        assertGt(afterPv.nominalLiqFee, 0);
        assertTrue(afterPv.liquidatable, "raw restoration does not reserve the prospective liquidation fee");
        assertFalse(afterPv.backstoppable);
        assertEq(perp.positionOwner(posIds.maker1), users.positionRecipient);
        uint128 liquidity = perp.makerDetails(posIds.maker1).liquidity;
        uint128 removed = liquidity / 10;
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, removed);
        assertEq(perp.makerDetails(posIds.maker1).liquidity, liquidity - removed);
        assertEq(perp.positionOwner(posIds.maker1), users.positionRecipient);
    }

    function test_backstopMaker() public whenBackstoppableMaker {
        BackstopSnapshot memory before;
        before.position = perp.positions(posIds.maker1);
        before.maker = perp.makerDetails(posIds.maker1);
        before.preview = perp.previewPosition(posIds.maker1);
        before.cumls = perp.cumulatives();
        (int24 tick, uint160 sqrtPrice, uint256 price, uint128 liquidity) = perp.poolState();
        before.poolState = abi.encode(tick, sqrtPrice, price, liquidity);
        before.marketState = abi.encode(
            perp.fundingState(),
            perp.openInterest(),
            perp.capacity(),
            perp.utilizationBand(),
            PerpMock(address(perp)).rawPhysicalCapacity()
        );
        (before.checkpoint, before.lpCheckpoint) =
            PerpMock(address(perp)).makerCheckpoints(before.maker.tickLower, before.maker.tickUpper, tick);
        before.payerBalance = USDC.balanceOf(users.backstopper);
        before.perpBalance = USDC.balanceOf(address(perp));
        before.totalMargin = perp.solvencyState().totalMargin;
        uint128 expectedMargin =
            (before.preview.settledMargin + int256(uint256(BACKSTOP_MARGIN))).toUint256().toUint128();

        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(int128(BACKSTOP_MARGIN), before.totalMargin + BACKSTOP_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.MakerBackstopped(
            posIds.maker1,
            BACKSTOP_MARGIN,
            users.positionRecipient,
            before.preview.pendingFunding,
            before.preview.pendingLpFees,
            expectedMargin,
            before.position.delta,
            before.maker.liquidity,
            before.cumls.fundingX96,
            before.checkpoint
        );
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posIds.maker1, users.maker1, users.positionRecipient);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);

        Position memory afterPos = perp.positions(posIds.maker1);
        Maker memory afterMaker = perp.makerDetails(posIds.maker1);
        assertEq(afterPos.margin, expectedMargin);
        assertEq(BalanceDelta.unwrap(afterPos.delta), BalanceDelta.unwrap(before.position.delta));
        assertEq(afterPos.lastCumlFundingX96, before.cumls.fundingX96);
        assertEq(afterMaker.tickLower, before.maker.tickLower);
        assertEq(afterMaker.tickUpper, before.maker.tickUpper);
        assertEq(afterMaker.liquidity, before.maker.liquidity);
        assertEq(afterMaker.lastCumlFunding.belowX96, before.checkpoint.belowX96);
        assertEq(afterMaker.lastCumlFunding.withinInventoryX192, before.checkpoint.withinInventoryX192);
        assertEq(afterMaker.lastFundingCorrectionX128, before.cumls.fundingCorrectionX128);
        assertEq(afterMaker.lastLpFeeGrowthInsideX128, before.lpCheckpoint);
        assertEq(USDC.balanceOf(users.backstopper), before.payerBalance - BACKSTOP_MARGIN);
        assertEq(USDC.balanceOf(address(perp)), before.perpBalance + BACKSTOP_MARGIN);
        assertEq(perp.solvencyState().totalMargin, before.totalMargin + BACKSTOP_MARGIN);
        assertEq(perp.positionOwner(posIds.maker1), users.positionRecipient);
        assertEq(
            abi.encode(
                perp.fundingState(),
                perp.openInterest(),
                perp.capacity(),
                perp.utilizationBand(),
                PerpMock(address(perp)).rawPhysicalCapacity()
            ),
            before.marketState,
            "backstop preserves exposure and capacity geometry"
        );
        (tick, sqrtPrice, price, liquidity) = perp.poolState();
        assertEq(abi.encode(tick, sqrtPrice, price, liquidity), before.poolState);
        PositionPreview memory afterPreview = perp.previewPosition(posIds.maker1);
        assertEq(afterPreview.pendingFunding, 0);
        assertEq(afterPreview.pendingLpFees, 0);
    }

    function test_backstopMaker_SelfRecipientPreservesOwnership() public whenBackstoppableMaker {
        expectNoOwnerUpdate(perp);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.maker1, EXPIRE_AFTER);

        assertEq(perp.positionOwner(posIds.maker1), users.maker1, "owner changed on self-recipient backstop");
    }

    // Helpers

    function _minimumRestorationDeposit() internal view returns (uint128) {
        PositionPreview memory pv = perp.previewPosition(posIds.maker1);
        (, uint24 liquidationRatio,) = marginRatios.makerMarginRatios();
        uint256 requiredEquity = pv.value.fullMulDivUp(liquidationRatio, E6);
        return (requiredEquity.toInt256() - pv.equity).toUint256().toUint128();
    }
}
