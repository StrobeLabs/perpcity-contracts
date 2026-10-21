// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {IPerp} from "src/interfaces/IPerp.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {IMarginRatios} from "src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {SettableMarginRatios} from "../../utils/PerpTestModules.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

contract SettableBand is IPriceImpact {
    using SafeCastLib for *;
    uint256 internal sqrtMin;
    uint256 internal sqrtMax = type(uint160).max;

    function setBand(uint256 sqrtMin_, uint256 sqrtMax_) external {
        (sqrtMin, sqrtMax) = (sqrtMin_, sqrtMax_);
    }

    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256) external view returns (uint256, uint256) {
        return (sqrtMin, sqrtMax);
    }
}

/// @dev V4 rounds a short's sale in the pool's favour, so the book above fills less than the ledger credited. A full
/// liquidation must still close the short without new liquidity, writing off only depth the ledger alone held.
contract LiquidationShortfallTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    int256 internal constant SHORT_SIZE = -0.2e6;
    uint128 internal constant SIZE = 0.2e6;

    struct WriteOffExpected {
        PositionPreview preview;
        Position position;
        SolvencyState solvency;
        FeeFund fund;
        SwapResult swap;
        address owner;
        uint256 ownerBalance;
        uint256 recipientBalance;
        uint256 marketBalance;
        int256 equity;
        uint256 deficit;
        uint256 insurance;
        uint256 covered;
        uint256 payout;
        uint256 reward;
        uint256 total;
    }

    // Reverts

    function test_liquidateTaker_Reverts_FullShort_WhenBandCutsRealDepth() public {
        SettableBand band = new SettableBand();
        Modules memory mods = modules;
        mods.priceImpact = IPriceImpact(address(band));
        perp = createPerp(mods);
        uint256 shortId = openBook(perp);
        drain(perp);

        // halfway back up the range: most of the short's own sale is out of reach
        (, uint160 sqrtPrice,,) = perp.poolState();
        band.setBand(0, (uint256(sqrtPrice) + TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER)) / 2);
        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        perp.liquidateTaker(shortId, users.liquidationFeeRecipient, SIZE);
    }

    function test_liquidateTaker_Reverts_FullShort_WhenBandExcludesAnyBuy() public {
        SettableBand band = new SettableBand();
        Modules memory mods = modules;
        mods.priceImpact = IPriceImpact(address(band));
        perp = createPerp(mods);
        uint256 shortId = openBook(perp);
        drain(perp);

        (, uint160 sqrtPrice,,) = perp.poolState();
        band.setBand(0, sqrtPrice);
        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        perp.liquidateTaker(shortId, users.liquidationFeeRecipient, SIZE);
    }

    function test_liquidateTaker_Reverts_PartialShort_InsufficientLiquidityToFill() public {
        uint256 shortId = _fragmentedShort();
        vm.expectRevert(Errors.InsufficientLiquidityToFill.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(shortId, users.liquidationFeeRecipient, SIZE - 1);
    }

    // Happy paths

    function test_liquidateTaker_FullShort_WritesOffUnfillableRemainder() public {
        openMakerAt(perp, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);
        int256 baseBefore = perp.fundingState().baseX96;
        uint256 shortId = openShort(perp);
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertEq(shortClose, SIZE, "the ledger credits the whole sale");

        drain(perp);
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        assertTrue(pv.liquidatable);

        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        assertEq(perp.openInterest().short, 0);
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, swapResultFromTakerClosed(logs), 0);
        assertEq(remainder, 1, "one atom written off");
        assertEq(accountedDeficit(perp, logs), uint256(-equity), "deficit includes the remainder at mark");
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
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, swapResultFromTakerClosed(logs), 0);
        assertGt(remainder, 1);
        assertEq(accountedDeficit(perp, logs), uint256(-equity));
    }

    function test_liquidateTaker_FullShort_WriteOffPaysOwnerRemainingEquity() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        Modules memory mods = modules;
        mods.marginRatios = IMarginRatios(address(ratios));
        perp = createPerp(mods);
        uint256 shortId = openBook(perp);

        // makes the solvent short liquidatable
        ratios.setTakerMarginRatios(6e6, 5e6, 0.02e6);
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertTrue(pv.liquidatable);
        assertGt(pv.equity, 0);

        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        uint256 ownerBefore = USDC.balanceOf(users.taker2);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        uint256 liqFee = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(liqFee, pv.nominalLiqFee);
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, swapResultFromTakerClosed(logs), liqFee);
        assertEq(remainder, 1);
        assertEq(USDC.balanceOf(users.taker2) - ownerBefore, uint256(equity), "owner pays the remainder at mark");
        assertEq(perp.solvencyState().badDebt, 0);
    }

    /// @dev Real depth parked beyond the band edge stays covered by the ledger, so it cannot block the write-off.
    function test_liquidateTaker_FullShort_WritesOff_DespiteLiquidityBeyondBand() public {
        uint256 shortId = openBook(perp);
        // above the post-drain band edge (mark ~$67.5 * 1.1)
        openMakerAt(perp, 43200, 43500, 10000000);
        drain(perp);

        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        assertEq(SIZE - uint256(int256(swapResultFromTakerClosed(logs).delta.amount0())), 1);
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(shortClose, uint256(perp.fundingState().inventoryX96) >> 96, "the far range stays covered");
    }

    /// @dev Two ranges with an empty gap between them: the buy-back crosses the gap at no cost and the write-off
    /// stops at the upper range's top, not at the first point where liquidity ran out.
    function test_liquidateTaker_FullShort_WritesOff_AcrossGapBetweenRanges() public {
        openMakerAt(perp, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);
        openMakerAt(perp, BELOW_TICK_UPPER + 2 * TICK_SPACING, 39000, BELOW_LIQUIDITY);
        uint256 shortId = openShort(perp);
        (int24 tick,,,) = perp.poolState();
        assertLt(tick, BELOW_TICK_UPPER, "the sale reaches the lower range");
        drain(perp);

        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, swapResultFromTakerClosed(logs), 0);
        assertGt(remainder, 0);
        assertEq(accountedDeficit(perp, logs), uint256(-equity));
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(39000), "stops at the top of the upper range");
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertEq(shortClose, 0);
    }

    /// @dev A thinner range lets the sale push the price below a bitmap word boundary. V4 splits the buy-back
    /// there even though no tick is initialized, so the search must floor that segment separately too.
    function test_liquidateTaker_FullShort_WritesOff_AcrossBitmapWordBoundary() public {
        openMakerAt(perp, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY / 2);
        uint256 shortId = openShort(perp);
        (int24 tick,,,) = perp.poolState();
        assertLt(tick, WORD_BOUNDARY_TICK, "the sale crosses the word boundary");
        assertGt(tick, BELOW_TICK_LOWER);
        drain(perp);

        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, swapResultFromTakerClosed(logs), 0);
        assertGt(remainder, 0);
        assertEq(accountedDeficit(perp, logs), uint256(-equity));
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER));
    }

    /// @dev The band edge sits exactly on the book's top tick: the search returns the cap, the pool crosses the tick,
    /// and the remainder is still pure ledger dust.
    function test_liquidateTaker_FullShort_WritesOff_WhenBandEndsOnBookTop() public {
        SettableBand band = new SettableBand();
        Modules memory mods = modules;
        mods.priceImpact = IPriceImpact(address(band));
        perp = createPerp(mods);
        uint256 shortId = openBook(perp);
        drain(perp);

        band.setBand(0, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER));
        PositionPreview memory pv = perp.previewPosition(shortId);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, swapResultFromTakerClosed(logs), 0);
        assertEq(remainder, 1);
        assertEq(accountedDeficit(perp, logs), uint256(-equity));
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER));
    }

    // Helpers

    function openMakerAt(Perp market, int24 tickLower, int24 tickUpper, uint128 liquidity) internal {
        OpenMakerParams memory params = maker1Params();
        (params.tickLower, params.tickUpper, params.liquidity) = (tickLower, tickUpper, liquidity);
        openMaker(market, params);
    }

    function openShort(Perp market) internal returns (uint256 shortId) {
        OpenTakerParams memory params = taker2Params();
        params.perpDelta = SHORT_SIZE;
        params.maxTotalFee = boundUSwapFee(SHORT_SIZE);
        shortId = openTaker(market, params);
    }

    function openBook(Perp market) internal returns (uint256 shortId) {
        openMakerAt(market, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);
        shortId = openShort(market);
    }

    /// @dev Index +50% for a week: the short's settled margin and equity go negative.
    function drain(Perp market) internal {
        moveIndexAndSettle(market, INITIAL_INDEX * 3 / 2, 1 weeks);
    }

    function liquidateFull(Perp market, uint256 posId) internal returns (Vm.Log[] memory logs) {
        WriteOffExpected memory e;
        e.preview = market.previewPosition(posId);
        e.position = market.positions(posId);
        e.solvency = market.solvencyState();
        e.fund = market.feeFund();
        assertEq(e.solvency.badDebt, 0);
        e.owner = market.positionOwner(posId);
        e.ownerBalance = USDC.balanceOf(e.owner);
        e.recipientBalance = USDC.balanceOf(users.liquidationFeeRecipient);
        e.marketBalance = USDC.balanceOf(address(market));
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(users.liquidator);
        market.liquidateTaker(posId, users.liquidationFeeRecipient, SIZE);
        logs = vm.getRecordedLogs();
        e.swap = swapResultFromTakerClosed(logs);
        vm.revertToState(snapshot);
        // Multi-segment fills expose their exact settled delta and replayed fees only in the swap result event.
        e.position.delta = e.position.delta + e.swap.delta;
        (, int256 pnl) = PerpLogic.valPnl(e.position.delta, e.preview.markPrice);
        e.equity = e.preview.settledMargin - e.swap.totalFeeAmt + pnl;
        e.reward = e.equity <= 0 ? 0 : e.preview.nominalLiqFee;
        if (e.reward != 0) assertGt(e.equity, int256(e.reward + 1000), "solvent fixture clears the dust reserve");
        e.deficit = e.equity < 0 ? uint256(-e.equity) : 0;
        e.insurance = e.fund.insurance + e.swap.insuranceFeeAmt + e.preview.pendingReserveUtil;
        e.covered = e.deficit < e.insurance ? e.deficit : e.insurance;
        e.payout = e.equity > 0 ? uint256(e.equity) - e.reward : 0;
        e.total = uint256(e.solvency.totalMargin) + e.covered - e.swap.feeFundFeeAmt - e.preview.pendingReserveUtil;
        if (e.preview.pendingReserveUtil != 0) {
            vm.expectEmit(address(market));
            emit IPerp.UtilizationReserveRealized(posId, e.preview.pendingReserveUtil, 0, e.preview.pendingReserveUtil);
        }
        if (e.deficit != 0) {
            vm.expectEmit(address(market));
            emit IPerp.BadDebtAccounted(e.deficit, e.covered, e.insurance - e.covered, uint128(e.deficit - e.covered));
        }
        vm.expectEmit(address(market));
        emit IPerp.MarginTransferred(-(e.payout).toInt128(), uint128(e.total - e.payout));
        vm.expectEmit(address(market));
        emit IPerp.TakerClosed(
            posId, e.owner, 0, e.swap, e.preview.pendingFunding, e.preview.pendingUtil, e.position.delta, 0, 0
        );
        vm.expectEmit(address(market));
        emit IPerp.TakerLiquidated(posId, users.liquidationFeeRecipient, SIZE, e.reward);
        vm.expectEmit(address(market));
        emit IPerp.MarginTransferred(-(e.reward).toInt128(), uint128(e.total - e.payout - e.reward));
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(posId, e.owner, address(0));
        vm.prank(users.liquidator);
        market.liquidateTaker(posId, users.liquidationFeeRecipient, SIZE);
        Position memory empty;
        assertEq(abi.encode(market.positions(posId)), abi.encode(empty));
        assertEq(abi.encode(market.takerDetails(posId)), abi.encode(Taker(0, 0)));
        assertEq(market.positionOwner(posId), address(0));
        assertEq(market.solvencyState().badDebt, e.deficit - e.covered);
        assertEq(market.solvencyState().totalMargin, e.total - e.payout - e.reward);
        assertEq(market.feeFund().insurance, e.insurance - e.covered);
        assertEq(market.feeFund().protocolFees, e.fund.protocolFees + e.swap.protocolFeeAmt);
        assertEq(market.feeFund().creatorFees, e.fund.creatorFees + e.swap.creatorFeeAmt);
        assertEq(USDC.balanceOf(e.owner), e.ownerBalance + e.payout);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), e.recipientBalance + e.reward);
        assertEq(USDC.balanceOf(address(market)), e.marketBalance - e.payout - e.reward);
    }

    function accountedDeficit(Perp market, Vm.Log[] memory logs) internal pure returns (uint256 deficit) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(market) && logs[i].topics[0] == IPerp.BadDebtAccounted.selector) {
                (deficit,,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint128));
            }
        }
    }

    /// @dev Closed short's equity: quote leg after the fill, less the unfilled remainder at mark.
    function closedEquity(PositionPreview memory pv, int256 quoteBefore, SwapResult memory sr, uint256 liqFee)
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
            openMakerAt(perp, upper - TICK_SPACING, upper, 200000000);
            upper -= TICK_SPACING;
        }
        shortId = openShort(perp);
        drain(perp);
    }
}
