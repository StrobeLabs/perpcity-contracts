// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PublishedPositionState} from "../../utils/PublishedPositionState.sol";
import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SettableMarginRatios, WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {Vm} from "forge-std/Vm.sol";

contract BackstopTakerTest is Base {
    using SafeTransferLib for address;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();
    }

    function test_backstopTaker_Reverts_DeadlineExpired() public {
        expectRevert_DeadlineExpired(
            users.backstopper,
            abi.encodeCall(perp.backstopTaker, (posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, 0))
        );
        assertEq(perp.positionOwner(posIds.taker1), users.taker1);
    }

    function test_backstopTaker_Reverts_NonTakerPosition() public {
        vm.expectRevert(Errors.NonTakerPosition.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1 + 1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_ZeroAddress() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, address(0), EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_MarginTooHigh() public {
        vm.expectRevert(Errors.MarginTooHigh.selector);
        perp.backstopTaker(posIds.taker1, uint128(type(int128).max) + 1, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_MarginRatioTooLow() public {
        uint128 insufficentMargin = 1e6;
        deal(USDC, users.backstopper, insufficentMargin);

        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, insufficentMargin, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopTaker() public {
        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        uint256 backstopperBalanceBefore = USDC.balanceOf(users.backstopper);

        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.taker1);
        vm.recordLogs();
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        Vm.Log[] memory publishedLogs = vm.getRecordedLogs();
        PublishedPositionState.check(perp, posIds.taker1, publishedBefore, publishedLogs);

        assertEq(USDC.balanceOf(users.backstopper), backstopperBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.positionOwner(posIds.taker1), users.positionRecipient);
        assertEq(
            perp.positions(posIds.taker1).lastCumlFundingX96,
            perp.cumulatives().fundingX96,
            "funding checkpoint must advance"
        );
    }

    function test_backstopTaker_SelfRecipientPreservesOwnership() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.recordLogs();
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.taker1, EXPIRE_AFTER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(perp.positionOwner(posIds.taker1), users.taker1, "owner changed on self-recipient backstop");
        assertFalse(hasOwnerUpdate(logs), "self-recipient backstop emitted an ownership update");

        // the unchanged owner can still adjust the position
        int128 marginDelta = 1e6;
        deal(USDC, users.taker1, uint128(marginDelta));
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, marginDelta));
    }

    /// @dev Characterizes the backstop/liquidation threshold asymmetry: the post-backstop gate
    /// requires full equity >= liqMarginRatio * value, while liquidation eligibility subtracts the
    /// prospective liquidation fee from equity first. A backstop restoring health anywhere inside
    /// [liqMr * val, liqMr * val + liqFee) is accepted yet immediately liquidatable in the next
    /// transaction. The window scales with the liquidation fee; a high-fee perp makes it wide
    /// enough to demonstrate deterministically with a modest backstop.
    function test_backstopTaker_MinimumBackstopCanBeImmediatelyLiquidatable() public {
        Perp highLiqFeePerp = createPerpWithLiqFee(1e6);
        openMaker(highLiqFeePerp, maker1Params());
        uint256 takerPosId = openTaker(highLiqFeePerp, taker1Params());

        // funding drains the long below the backstop ratio
        moveIndexAndSettle(highLiqFeePerp, INITIAL_INDEX * 17 / 20, 4 days);

        // the backstop passes both gates (below backstop ratio before, above liq ratio after)...
        uint128 marginIn = 10e6;
        deal(USDC, users.backstopper, marginIn);
        vm.prank(users.backstopper);
        highLiqFeePerp.backstopTaker(takerPosId, marginIn, users.positionRecipient, EXPIRE_AFTER);
        assertEq(highLiqFeePerp.positionOwner(takerPosId), users.positionRecipient);

        // ...yet the received position is liquidatable in the very next transaction, because the
        // eligibility check subtracts the liquidation fee the backstop gate ignored
        uint128 perpAmount = fullTakerAmount(highLiqFeePerp, takerPosId);
        vm.prank(users.liquidator);
        highLiqFeePerp.liquidateTaker(takerPosId, users.liquidationFeeRecipient, perpAmount);

        assertEq(highLiqFeePerp.positionOwner(takerPosId), address(0), "full liquidation clears ownership");
    }

    function test_backstopTaker_DeadlineEqualsBlockTimestamp() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, uint64(block.timestamp));

        assertEq(perp.positionOwner(posIds.taker1), users.positionRecipient);
    }

    function test_backstopTaker_RecipientCanCloseImmediatelyForNoMoreThanEquity() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.priceImpact = new WidePriceImpact();
        Perp market = createPerp(m);
        openMaker(
            market, OpenMakerParams(users.maker1, 100_000e6, 36870, 40950, 2e9, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
        uint256 posId = openTaker(
            market, OpenTakerParams(users.taker1, 20e6, 2e6, type(uint256).max, type(uint256).max, EXPIRE_AFTER)
        );
        ratios.setTakerMarginRatios(0.9e6, 0.8e6, 0.7e6);
        assertTrue(market.previewPosition(posId).backstoppable);

        uint128 marginIn = 100e6;
        deal(USDC, users.backstopper, marginIn);
        vm.prank(users.backstopper);
        market.backstopTaker(posId, marginIn, users.backstopper, EXPIRE_AFTER);

        AdjustTakerParams memory close = AdjustTakerParams(posId, 0, -2e6, 0, type(uint256).max, true, EXPIRE_AFTER);
        vm.prank(users.taker1);
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        market.adjustTaker(close);

        int256 equityAtMark = market.previewPosition(posId).equity;
        vm.prank(users.backstopper);
        market.adjustTaker(close);
        uint256 paid = USDC.balanceOf(users.backstopper);
        assertEq(market.positionOwner(posId), address(0));
        assertLe(int256(paid), equityAtMark, "close pays no more than equity at mark");
        assertGt(paid, marginIn, "the recipient keeps the previous owner's residual equity (section 4.2)");
    }
}
