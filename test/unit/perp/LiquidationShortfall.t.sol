// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { Q96, TICK_SPACING, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    BalanceDelta,
    FeeFund,
    Modules,
    Position,
    PositionPreview,
    SolvencyState,
    SwapResult,
    Taker
} from "src/libraries/Structs.sol";
import { Base } from "./../../Base.sol";
import { IPerpMock } from "./../../mocks/IPerpMock.sol";
import { SettableMarginRatios } from "./../../mocks/MarginRatios.sol";
import { SettableBand } from "./../../mocks/PriceImpact.sol";

/// @dev V4 rounds a short's sale in the pool's favour, so the book above fills less than the ledger credited. A full
/// liquidation must still close the short without new liquidity, writing off only depth the ledger alone held.
contract LiquidationShortfallTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    struct WriteOffExpected {
        PositionPreview preview;
        Position position;
        SolvencyState solvency;
        FeeFund fund;
        SwapResult swap;
        address owner;
        uint256 ownerBalance;
        uint256 recipientBalance;
        uint256 perpBalance;
        int256 equity;
        uint256 deficit;
        uint256 insurance;
        uint256 covered;
        uint256 payout;
        uint256 reward;
        uint256 total;
    }

    int256 internal constant SHORT_SIZE = -0.2e6;
    uint128 internal constant SIZE = 0.2e6;

    // Reverts

    function test_liquidateTaker_Reverts_PriceImpactTooHigh_FullShortBandCutsRealDepth() public {
        SettableBand band = _createBandPerp();
        uint256 shortId = _openBook(perp);
        _drain(perp);

        // halfway back up the range: most of the short's own sale is out of reach
        (, uint160 sqrtPrice,,) = perp.poolState();
        band.setBand(0, (uint256(sqrtPrice) + TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER)) / 2);
        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        perp.liquidateTaker(shortId, users.liquidationFeeRecipient, SIZE);
    }

    function test_liquidateTaker_Reverts_PriceImpactTooHigh_FullShortBandExcludesAnyBuy() public {
        SettableBand band = _createBandPerp();
        uint256 shortId = _openBook(perp);
        _drain(perp);

        (, uint160 sqrtPrice,,) = perp.poolState();
        band.setBand(0, sqrtPrice);
        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        perp.liquidateTaker(shortId, users.liquidationFeeRecipient, SIZE);
    }

    function test_liquidateTaker_Reverts_InsufficientLiquidityToFill_PartialShort() public {
        uint256 shortId = _fragmentedShort();
        vm.expectRevert(Errors.InsufficientLiquidityToFill.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(shortId, users.liquidationFeeRecipient, SIZE - 1);
    }

    // Happy paths

    function test_liquidateTaker_FullShort_WritesOffUnfillableRemainder() public {
        openMaker(makerParams(users.maker1, MAKER_1_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY));
        int256 baseBefore = perp.fundingState().baseX96;
        uint256 shortId = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, SHORT_SIZE));
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertEq(shortClose, SIZE, "the ledger credits the whole sale");

        _drain(perp);
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        assertTrue(pv.liquidatable);

        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        (SwapResult memory swap, uint256 deficit) = _liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        assertEq(perp.openInterest().short, 0);
        (int256 equity, uint256 remainder) = _closedEquity(pv, quoteBefore, swap, 0);
        assertEq(remainder, 1, "one atom written off");
        assertEq(deficit, uint256(-equity), "deficit includes the remainder at mark");
        (, shortClose) = perp.physicalCloseCapacity();
        assertEq(shortClose, 0, "the ledger-only depth is gone");
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER), "stops at the top of the book");
        assertEq(perp.fundingState().baseX96, baseBefore, "the written-off remainder leaves the funding base");
    }

    /// @dev Adjacent narrow ranges: each crossed segment rounds separately, so more than one atom goes unfilled.
    function test_liquidateTaker_FullShort_FragmentedBook_WritesOffPerSegmentRounding() public {
        uint256 shortId = _fragmentedShort();
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        (SwapResult memory swap, uint256 deficit) = _liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = _closedEquity(pv, quoteBefore, swap, 0);
        assertGt(remainder, 1);
        assertEq(deficit, uint256(-equity));
    }

    function test_liquidateTaker_FullShort_WriteOffPaysOwnerRemainingEquity() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        vm.label(address(ratios), "SettableMarginRatios");
        Modules memory mods = modules;
        mods.marginRatios = ratios;
        perp = createPerp(mods);
        uint256 shortId = _openBook(perp);

        // makes the solvent short liquidatable
        ratios.setTakerMarginRatios(6e6, 5e6, TAKER_BACKSTOP_RATIO);
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertTrue(pv.liquidatable);
        assertGt(pv.equity, 0);

        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        uint256 ownerBefore = USDC.balanceOf(users.taker2);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        (SwapResult memory swap,) = _liquidateFull(perp, shortId);

        uint256 liqFee = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(liqFee, pv.nominalLiqFee);
        (int256 equity, uint256 remainder) = _closedEquity(pv, quoteBefore, swap, liqFee);
        assertEq(remainder, 1);
        assertEq(USDC.balanceOf(users.taker2) - ownerBefore, uint256(equity), "owner pays the remainder at mark");
        assertEq(perp.solvencyState().badDebt, 0);
    }

    /// @dev The written-off remainder is never closed again, so no close reserve shields the owner's equity from
    /// a nominal fee above it: the liquidator takes all of it.
    function test_liquidateTaker_FullShort_WriteOffCapsFeeAtEquity() public {
        perp = createPerpWithLiqFee(1e6);
        uint256 shortId = _openBook(perp);
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertTrue(pv.liquidatable);

        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        uint256 ownerBefore = USDC.balanceOf(users.taker2);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        (SwapResult memory swap,) = _liquidateFull(perp, shortId);

        (int256 equity, uint256 remainder) = _closedEquity(pv, quoteBefore, swap, 0);
        assertEq(remainder, 1);
        assertGt(equity, 0);
        assertLt(uint256(equity), pv.nominalLiqFee, "the fee exceeds equity");
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore, uint256(equity), "fee is all equity");
        assertEq(USDC.balanceOf(users.taker2), ownerBefore, "owner receives nothing");
    }

    /// @dev Real depth parked beyond the band edge stays covered by the ledger, so it cannot block the write-off.
    function test_liquidateTaker_FullShort_WritesOff_DespiteLiquidityBeyondBand() public {
        uint256 shortId = _openBook(perp);
        // above the post-drain band edge (mark ~$67.5 * 1.1)
        openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 43_200, 43_500, 10_000_000));
        _drain(perp);

        (SwapResult memory swap,) = _liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        assertEq(SIZE - uint256(int256(swap.delta.amount0())), 1);
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(shortClose, uint256(perp.fundingState().inventoryX96) >> 96, "the far range stays covered");
    }

    /// @dev Two ranges with an empty gap between them: the buy-back crosses the gap at no cost and the write-off
    /// stops at the upper range's top, not at the first point where liquidity ran out.
    function test_liquidateTaker_FullShort_WritesOff_AcrossGapBetweenRanges() public {
        int24 upperRangeTop = 39_000;
        openMaker(makerParams(users.maker1, MAKER_1_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY));
        openMaker(
            makerParams(
                users.maker1, MAKER_1_MARGIN, BELOW_TICK_UPPER + 2 * TICK_SPACING, upperRangeTop, BELOW_LIQUIDITY
            )
        );
        uint256 shortId = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, SHORT_SIZE));
        (int24 tick,,,) = perp.poolState();
        assertLt(tick, BELOW_TICK_UPPER, "the sale reaches the lower range");
        _drain(perp);

        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        (SwapResult memory swap, uint256 deficit) = _liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = _closedEquity(pv, quoteBefore, swap, 0);
        assertGt(remainder, 0);
        assertEq(deficit, uint256(-equity));
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(upperRangeTop), "stops at the top of the upper range");
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertEq(shortClose, 0);
    }

    /// @dev A thinner range lets the sale push the price below a bitmap word boundary. V4 splits the buy-back
    /// there even though no tick is initialized, so the search must floor that segment separately too.
    function test_liquidateTaker_FullShort_WritesOff_AcrossBitmapWordBoundary() public {
        openMaker(makerParams(users.maker1, MAKER_1_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY / 2));
        uint256 shortId = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, SHORT_SIZE));
        (int24 tick,,,) = perp.poolState();
        assertLt(tick, WORD_BOUNDARY_TICK, "the sale crosses the word boundary");
        assertGt(tick, BELOW_TICK_LOWER);
        _drain(perp);

        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        (SwapResult memory swap, uint256 deficit) = _liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = _closedEquity(pv, quoteBefore, swap, 0);
        assertGt(remainder, 0);
        assertEq(deficit, uint256(-equity));
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER));
    }

    /// @dev The band edge sits exactly on the book's top tick: the search returns the cap, the pool crosses the tick,
    /// and the remainder is still pure ledger dust.
    function test_liquidateTaker_FullShort_WritesOff_WhenBandEndsOnBookTop() public {
        SettableBand band = _createBandPerp();
        uint256 shortId = _openBook(perp);
        _drain(perp);

        band.setBand(0, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER));
        PositionPreview memory pv = perp.previewPosition(shortId);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        (SwapResult memory swap, uint256 deficit) = _liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = _closedEquity(pv, quoteBefore, swap, 0);
        assertEq(remainder, 1);
        assertEq(deficit, uint256(-equity));
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER));
    }

    // Helpers

    /// @dev Replaces the default market with one whose price-impact band the returned `SettableBand` sets.
    function _createBandPerp() internal returns (SettableBand band) {
        band = new SettableBand();
        vm.label(address(band), "SettableBand");
        Modules memory mods = modules;
        mods.priceImpact = band;
        perp = createPerp(mods);
    }

    /// @dev A maker1 range below the price and the taker2 short that sells into it.
    function _openBook(IPerp _perp) internal returns (uint256 shortId) {
        openMaker(_perp, makerParams(users.maker1, MAKER_1_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY));
        shortId = openTaker(_perp, takerParams(users.taker2, TAKER_2_MARGIN, SHORT_SIZE));
    }

    /// @dev Index +50% for a week: the short's settled margin and equity go negative.
    function _drain(IPerp _perp) internal {
        moveIndexAndSettle(_perp, INITIAL_INDEX * 3 / 2, 1 weeks);
    }

    /// @dev Fully liquidates a short, asserting every event, ledger and balance. A dry run reads the swap result from
    /// its `TakerClosed` event; returns that swap result and the bad debt the liquidation accounted.
    function _liquidateFull(IPerpMock _perp, uint256 posId) internal returns (SwapResult memory, uint256) {
        WriteOffExpected memory e;
        e.preview = _perp.previewPosition(posId);
        e.position = _perp.positions(posId);
        e.solvency = _perp.solvencyState();
        e.fund = _perp.feeFund();
        assertEq(e.solvency.badDebt, 0);
        e.owner = _perp.positionOwner(posId);
        e.ownerBalance = USDC.balanceOf(e.owner);
        e.recipientBalance = USDC.balanceOf(users.liquidationFeeRecipient);
        e.perpBalance = USDC.balanceOf(address(_perp));
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(users.liquidator);
        _perp.liquidateTaker(posId, users.liquidationFeeRecipient, SIZE);
        e.swap = _swapResultFromTakerClosed(vm.getRecordedLogs());
        vm.revertToState(snapshot);
        // Multi-segment fills expose their exact settled delta and replayed fees only in the swap result event.
        e.position.delta = e.position.delta + e.swap.delta;
        (, int256 pnl) = perp.valPnl(e.position.delta, e.preview.markPrice);
        e.equity = e.preview.settledMargin - e.swap.totalFeeAmt + pnl;
        // A full close reserves nothing for the written-off remainder, so equity alone caps the fee.
        e.reward = e.equity <= 0 ? 0 : e.preview.nominalLiqFee.min(uint256(e.equity));
        e.deficit = e.equity < 0 ? uint256(-e.equity) : 0;
        e.insurance = e.fund.insurance + e.swap.insuranceFeeAmt + e.preview.pendingReserveUtil;
        e.covered = e.deficit < e.insurance ? e.deficit : e.insurance;
        e.payout = e.equity > 0 ? uint256(e.equity) - e.reward : 0;
        e.total = uint256(e.solvency.totalMargin) + e.covered - e.swap.feeFundFeeAmt - e.preview.pendingReserveUtil;
        if (e.preview.pendingReserveUtil != 0) {
            vm.expectEmit(address(_perp));
            emit IPerp.UtilizationReserveRealized(posId, e.preview.pendingReserveUtil, 0, e.preview.pendingReserveUtil);
        }
        if (e.deficit != 0) {
            vm.expectEmit(address(_perp));
            emit IPerp.BadDebtAccounted(e.deficit, e.covered, e.insurance - e.covered, uint128(e.deficit - e.covered));
        }
        if (e.payout != 0) {
            vm.expectEmit(address(_perp));
            emit IPerp.MarginTransferred(-(e.payout).toInt128(), uint128(e.total - e.payout));
        }
        vm.expectEmit(address(_perp));
        emit IPerp.TakerClosed(
            posId,
            e.owner,
            0,
            e.swap,
            e.preview.pendingFunding,
            e.preview.pendingUtil,
            e.position.delta,
            0,
            0
        );
        vm.expectEmit(address(_perp));
        emit IPerp.TakerLiquidated(posId, users.liquidationFeeRecipient, SIZE, e.reward);
        if (e.reward != 0) {
            vm.expectEmit(address(_perp));
            emit IPerp.MarginTransferred(-(e.reward).toInt128(), uint128(e.total - e.payout - e.reward));
        }
        vm.expectEmit(address(_perp));
        emit IPerp.PositionOwnerUpdated(posId, e.owner, address(0));
        vm.prank(users.liquidator);
        _perp.liquidateTaker(posId, users.liquidationFeeRecipient, SIZE);
        Position memory empty;
        assertEq(_perp.positions(posId), empty);
        assertEq(_perp.takerDetails(posId), Taker(0, 0));
        assertEq(_perp.positionOwner(posId), address(0));
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: (e.deficit - e.covered).toUint128(),
            totalMargin: (e.total - e.payout - e.reward).toUint128()
        });
        assertEq(_perp.solvencyState(), expectedSolvency);
        FeeFund memory expectedFees = FeeFund({
            insurance: (e.insurance - e.covered).toUint80(),
            creatorFees: (e.fund.creatorFees + e.swap.creatorFeeAmt).toUint80(),
            protocolFees: (e.fund.protocolFees + e.swap.protocolFeeAmt).toUint80()
        });
        assertEq(_perp.feeFund(), expectedFees);
        assertEq(USDC.balanceOf(e.owner), e.ownerBalance + e.payout);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), e.recipientBalance + e.reward);
        assertEq(USDC.balanceOf(address(_perp)), e.perpBalance - e.payout - e.reward);
        return (e.swap, e.deficit);
    }

    /// @dev Closed short's equity: quote leg after the fill, less the unfilled remainder at mark.
    function _closedEquity(
        PositionPreview memory pv,
        int256 quoteBefore,
        SwapResult memory sr,
        uint256 liqFee
    )
        internal
        pure
        returns (int256 equity, uint256 remainder)
    {
        remainder = SIZE - uint256(int256(sr.delta.amount0()));
        equity = pv.settledMargin - sr.totalFeeAmt - int256(liqFee) + quoteBefore + sr.delta.amount1()
            - int256(remainder.fullMulDiv(pv.markPrice, Q96));
    }

    function _fragmentedShort() internal returns (uint256 shortId) {
        (int24 tick,,,) = perp.poolState();
        int24 upper = tick - tick % TICK_SPACING;
        for (uint256 i = 0; i < 6; i++) {
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, upper - TICK_SPACING, upper, 200_000_000));
            upper -= TICK_SPACING;
        }
        shortId = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, SHORT_SIZE));
        _drain(perp);
    }

    /// @dev The swap result of the first TakerClosed event.
    function _swapResultFromTakerClosed(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (, sr,,,,) = abi.decode(logs[i].data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
                return sr;
            }
        }
        revert("TakerClosed not found");
    }
}
