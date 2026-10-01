// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {Errors} from "src/libraries/Errors.sol";
import {PerpAdmissionLogic} from "src/libraries/PerpAdmissionLogic.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FlatFees, FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev Side flips settle close-then-open on the same posId; same-side increases keep one swap and
/// split admission legs so a new fill cannot cancel a prior loss for initial-margin admission.
contract FlipAdmissionTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for int256;

    uint256 internal constant SIZE = 10e6;
    uint128 internal constant SHORT_MARGIN = 60e6;
    uint256 internal constant HIGH_INDEX = INITIAL_INDEX * 120 / 100;
    uint256 internal constant MID_INDEX = INITIAL_INDEX * 105 / 100;
    /// @dev Just inside the 2% impact band under MID_INDEX, and below the blended entry of the two legs.
    uint256 internal constant LOW_AMM = INITIAL_INDEX * 104 / 100;
    int24 internal constant TICK_LOWER = 30_000;
    int24 internal constant TICK_UPPER = 48_000;
    uint128 internal constant LIQUIDITY = 1e12;
    uint128 internal constant ARB_MARGIN = 200_000e6;

    Perp internal perp;

    /// @dev Keep forge-std's balance-slot probing out of the optimizer's inlined margin-search loops.
    function fundUsdc(address holder, uint256 amount) external {
        deal(USDC, holder, amount);
    }

    function setUp() public override {
        super.setUp();
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        modules.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        modules.marginRatios = new FlatMarginRatios(0, 0, 0, 0.1e6, 0.07e6, 0.04e6);
        modules.priceImpact = new PriceImpact(CORE_OWNER, 0.02e18);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        _seedMaker(perp);
    }

    function test_adjustTaker_FlipThenWithdraw_MeetsAdmissionAndKeepsSingleLeg() public {
        uint256 shortId = _openTaker(-int256(SIZE), SHORT_MARGIN);
        updateBeacon(INITIAL_INDEX * 108 / 100);
        _liftPool(INITIAL_INDEX * 104 / 100);

        int256 flipDelta = _minMarginDelta(shortId, 2 * int256(SIZE));
        _applyAdjust(shortId, int128(flipDelta), 2 * int256(SIZE));

        Position memory afterFlip = position(perp, shortId);
        assertEq(afterFlip.leg1.amount0, 0, "flip replaces with one leg");
        assertEq(afterFlip.leg0.amount0, afterFlip.delta.amount0(), "single leg equals delta");
        assertEq(afterFlip.leg0.amount1, afterFlip.delta.amount1(), "gap 0 after flip");

        int256 withdraw = _minMarginDelta(shortId, 0);
        if (withdraw < 0) _applyAdjust(shortId, int128(withdraw), 0);
        assertTrue(perp.previewPosition(shortId).meetsInitialMargin, "post-withdraw below admission");
    }

    function test_adjustTaker_FlipThenWithdraw_BadDebtMatchesSuppressedPayoutCloseOpen() public {
        modules.priceImpact = new PriceImpact(CORE_OWNER, 0.5e18);
        Perp wide = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("flip-bad-debt"),
                openWithdrawalConfig()
            )
        );
        _seedMaker(wide);

        uint256 posId = _openTakerOn(wide, -int256(SIZE), 300e6);
        updateBeacon(INITIAL_INDEX * 140 / 100);
        _liftPoolOn(wide, INITIAL_INDEX * 120 / 100);

        uint256 snap = vm.snapshotState();
        (uint256 splitId,) = _closeThenReopenKeepEquityOn(wide, posId, int256(SIZE));
        int256 wSplit = _minMarginDeltaOn(wide, splitId, 0);
        if (wSplit < 0) _applyAdjustOn(wide, splitId, int128(wSplit), 0);
        _crashAndLiquidate(wide, splitId);
        uint128 splitBadDebt = wide.solvencyState().badDebt;
        vm.revertToState(snap);

        int256 flipDelta = _minMarginDeltaOn(wide, posId, 2 * int256(SIZE));
        _applyAdjustOn(wide, posId, int128(flipDelta), 2 * int256(SIZE));
        int256 withdraw = _minMarginDeltaOn(wide, posId, 0);
        if (withdraw < 0) _applyAdjustOn(wide, posId, int128(withdraw), 0);
        _crashAndLiquidate(wide, posId);

        assertEq(wide.solvencyState().badDebt, splitBadDebt, "flip path booked different bad debt");
        assertEq(wide.solvencyState().badDebt, 0, "expected zero bad debt");
    }

    /// @dev Net USDC a flip must post is at least the close-then-open net, and the gap is at most the
    /// pro-rata over-exclusion of the new leg's fill (the new leg prints later, at a worse price).
    function test_adjustTaker_Flip_MarginWithinCloseOpenAndProRata() public {
        uint256 shortId = _openTaker(-int256(SIZE), SHORT_MARGIN);
        updateBeacon(INITIAL_INDEX * 108 / 100);
        _liftPool(INITIAL_INDEX * 104 / 100);

        uint256 snap = vm.snapshotState();
        int256 closeOpenCash = _closeOpenNetCash(perp, shortId, int256(SIZE));
        vm.revertToState(snap);

        uint256 slack = _proRataSlack(perp, shortId, 2 * int256(SIZE));
        int256 flipCash = _minMarginDeltaExact(perp, shortId, 2 * int256(SIZE));
        assertGe(flipCash, closeOpenCash, "flip needs less margin than close-then-open");
        assertLe(flipCash - closeOpenCash, int256(slack) + 1, "flip exceeds the pro-rata conservatism");
    }

    /// @dev An increase must cover the same mark loss a close-then-open charges. The round trip also pays pool
    /// slippage the increase never trades, so that extra realized-versus-mark loss is taken back out before comparing.
    /// The pro-rata slack is zero here: the new leg is the whole swap.
    function test_adjustTaker_Increase_MarginWithinCloseOpenAndProRata() public {
        uint256 posId = _openTaker(int256(SIZE), 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _dropPool(INITIAL_INDEX * 905 / 1000);

        PositionPreview memory before = perp.previewPosition(posId);
        int256 posted = int256(uint256(position(perp, posId).margin));
        int256 markLoss = before.unrealizedPnl < 0 ? -before.unrealizedPnl : int256(0);

        uint256 snap = vm.snapshotState();
        int256 size = position(perp, posId).delta.amount0();
        uint256 balBefore = USDC.balanceOf(TAKER_1_HOLDER);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(posId, 0, -size));
        uint256 refund = USDC.balanceOf(TAKER_1_HOLDER) - balBefore;
        uint256 deposit = _minOpenMargin(perp, 2 * int256(SIZE));
        vm.revertToState(snap);

        int256 closeOpenCash = int256(deposit) - int256(refund);
        int256 roundTripSlippage = posted - int256(refund) - markLoss;
        if (roundTripSlippage < 0) roundTripSlippage = 0;
        int256 comparable = closeOpenCash - roundTripSlippage;

        uint256 slack = _proRataSlack(perp, posId, int256(SIZE));
        int256 increaseCash = _minMarginDeltaExact(perp, posId, int256(SIZE));
        assertGe(increaseCash, comparable, "increase covers less than the mark loss");
        assertLe(increaseCash - comparable, int256(slack) + 1, "increase exceeds the pro-rata conservatism");
    }

    /// @dev A cap above either hop and below their sum must revert. Checking only one hop would let it through.
    function test_adjustTaker_Flip_RevertsWhenMaxFeeSitsBetweenHopFees() public {
        Perp taxed = _perpWith(new FlatFees(0, 0, 0.02e6, 0, 0, 0), new PriceImpact(CORE_OWNER, 0.5e18));
        uint256 posId = _openTakerOn(taxed, -int256(SIZE), 400e6);
        (int256 closeFee, int256 openFee) = _flipHopFees(taxed, posId, int256(SIZE));
        assertGt(closeFee, 0, "close hop charged no fee");
        assertGt(openFee, 0, "open hop charged no fee");

        uint256 cap = uint256(closeFee + openFee - 1);
        assertGt(cap, uint256(closeFee), "cap must exceed the close hop");
        assertGt(cap, uint256(openFee), "cap must exceed the open hop");

        _expectFlipRevert(taxed, posId, cap, Errors.MaxTotalFeeExceeded.selector);
        _expectFlipRevert(taxed, posId, uint256(closeFee + openFee), bytes4(0));
        assertGt(position(taxed, posId).delta.amount0(), 0, "sum of the hop fees must admit the flip");
    }

    /// @dev The close hop skips the band. The open hop still rejects a final price outside the pre-trade band.
    function test_adjustTaker_Flip_RevertsWhenFinalPriceLeavesBand() public {
        PriceImpact tight = new PriceImpact(CORE_OWNER, 0.5e18);
        Perp market = _perpWith(new FlatFees(0, 0, 0, 0, 0, 0), tight);
        uint256 posId = _openTakerOn(market, -int256(SIZE), 400e6);
        // Pin the band to the mark after the short has already moved the pool, so the buy back through
        // the mark and out the other side is the direction the band forbids.
        vm.prank(CORE_OWNER);
        tight.setPriceImpactBound(0);

        _expectFlipRevert(market, posId, type(uint256).max, Errors.PriceImpactTooHigh.selector);
    }

    function test_adjustTaker_IncreaseThenWithdraw_KeepsTwoLegsAndAdmission() public {
        uint256 posId = _openTaker(int256(SIZE), 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _dropPool(INITIAL_INDEX * 905 / 1000);
        assertLt(perp.previewPosition(posId).unrealizedPnl, 0, "pre-increase loss");

        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));

        Position memory pos = position(perp, posId);
        assertTrue(pos.leg0.amount0 != 0 && pos.leg1.amount0 != 0, "increase should keep two legs");
        assertEq(int256(pos.leg0.amount0) + int256(pos.leg1.amount0), int256(pos.delta.amount0()), "legs sum");

        int256 withdraw = _minMarginDelta(posId, 0);
        if (withdraw < 0) _applyAdjust(posId, int128(withdraw), 0);
        assertTrue(perp.previewPosition(posId).meetsInitialMargin, "withdraw spent fill against loss");
    }

    function test_adjustTaker_Increase_OneSwapNotRoundTrip() public {
        uint256 posId = _openTaker(int256(SIZE), 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _dropPool(INITIAL_INDEX * 905 / 1000);

        Position memory before = position(perp, posId);
        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        vm.recordLogs();
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));
        SwapResult memory sr = _swapResultFromTakerAdjusted(vm.getRecordedLogs());

        assertEq(sr.delta.amount0(), int128(int256(SIZE)), "increase must swap only the add");
        assertEq(
            int256(position(perp, posId).delta.amount0()),
            int256(before.delta.amount0()) + int256(SIZE),
            "stored size grew by add only"
        );
    }

    function test_adjustTaker_Increase_SucceedsTowardBandAsOneSwap() public {
        uint256 posId = _openTaker(int256(SIZE), 80e6);
        updateBeacon(INITIAL_INDEX * 2);
        perp.touch();
        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));
        assertEq(int256(position(perp, posId).delta.amount0()), 2 * int256(SIZE));
    }

    /// @dev Buying the dip and selling it back fills below the blended entry, so this gap is a locked-in loss.
    /// The old assertion required every gap to be non-negative, which only held because the loss was parked on a leg.
    function test_adjustTaker_PartialReduce_DippedLongLocksLossAndClosePaysQuote() public {
        uint256 posId = _openTaker(int256(SIZE), 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _dropPool(INITIAL_INDEX * 905 / 1000);
        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));

        _applyAdjust(posId, 0, -int256(SIZE));
        Position memory pos = position(perp, posId);
        int256 gap = int256(pos.delta.amount1()) - int256(pos.leg0.amount1) - int256(pos.leg1.amount1);
        assertLt(gap, 0, "selling below the blended entry locks a quote loss");

        uint256 beforeBal = USDC.balanceOf(TAKER_1_HOLDER);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(posId, 0, -int256(pos.delta.amount0())));
        assertGt(USDC.balanceOf(TAKER_1_HOLDER), beforeBal, "full close must pay residual quote");
    }

    function test_adjustTaker_PartialReduce_FavourableResidualStaysOffLossLeg() public {
        uint256 posId = _openTaker(int256(SIZE), 200e6);
        updateBeacon(INITIAL_INDEX * 99 / 100);
        // Above the entry and inside the 2% band over the lowered mark, so the reduce locks a gain.
        _nudgeAmm(INITIAL_INDEX * 1008 / 1000);

        Position memory before = position(perp, posId);
        _applyAdjust(posId, 0, -int256(SIZE) / 5);
        Position memory pos = position(perp, posId);
        int256 gap = _admissionGap(pos);
        assertGt(gap, 0, "selling above entry leaves a positive gap");
        assertEq(pos.leg1.amount0, 0, "sole leg");

        uint256 mark = perp.previewPosition(posId).markPrice;
        int256 legPnl = _quotePnl(pos.leg0.amount0, pos.leg0.amount1, mark);
        assertLt(legPnl, 0, "remaining leg is still a loss");
        assertEq(
            int256(pos.leg0.amount1),
            int256(_scaleQuote(before.leg0.amount1, pos.delta.amount0().abs(), before.delta.amount0().abs())),
            "favourable residual must stay off the loss leg"
        );
        assertEq(PerpAdmissionLogic.admissionPnl(pos, mark), legPnl, "positive gap must not raise admission");
    }

    function test_adjustTaker_Flip_EmitsFoldedQuote() public {
        uint256 shortId = _openTaker(-int256(SIZE), SHORT_MARGIN);
        updateBeacon(INITIAL_INDEX * 108 / 100);
        _liftPool(INITIAL_INDEX * 104 / 100);
        int256 flipDelta = _minMarginDelta(shortId, 2 * int256(SIZE));
        vm.recordLogs();
        _applyAdjust(shortId, int128(flipDelta), 2 * int256(SIZE));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerAdjusted.selector) {
                (,,,,, int256 foldedQuote) =
                    abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256, int256));
                assertTrue(foldedQuote != 0, "flip must emit nonzero foldedQuote");
                return;
            }
        }
        revert("TakerAdjusted not found");
    }

    /// @dev A partial reduce sells below the blended entry, so the quote shortfall is negative, while the
    /// cheap leg's mark PnL still covers that shortfall. Parking the residual on the winner would hide it.
    function test_adjustTaker_PartialReduce_LockedInLossLowersAdmissionByFullShortfall() public {
        uint256 posId = _lockQuoteLoss(400e6, -int256(SIZE) / 5);
        (Position memory pos, int256 gap) = _assertShortfallHiddenOnWinner(posId);
        // The increase posted only the admission minimum at the high mark. Top up so the lowered mark
        // still clears initial margin, and the gate then binds on the shortfall rather than on insolvency.
        _applyAdjust(posId, 300e6, 0);
        pos = position(perp, posId);

        assertTrue(perp.previewPosition(posId).meetsInitialMargin, "healthy before withdrawing the shortfall");
        int256 allowed = _minMarginDelta(posId, 0);
        assertLt(allowed, 0, "admission still leaves margin to withdraw");
        assertGt(allowed + gap, -int256(uint256(pos.margin)), "extra withdraw stays inside posted margin");

        vm.startPrank(TAKER_1_HOLDER);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.adjustTaker(_adjust(posId, int128(allowed + gap), 0));
        vm.stopPrank();

        _applyAdjust(posId, int128(allowed), 0);
        assertTrue(perp.previewPosition(posId).meetsInitialMargin, "boundary withdraw still meets admission");
    }

    function test_adjustTaker_PartialReduce_LockedInLossSurvivesMarkMove() public {
        uint256 posId = _lockQuoteLoss(400e6, -int256(SIZE) / 5);
        int256 gap = _admissionGap(position(perp, posId));
        int256 paper = perp.previewPosition(posId).unrealizedPnl;

        updateBeacon(HIGH_INDEX);
        Position memory pos = position(perp, posId);
        PositionPreview memory pv = perp.previewPosition(posId);
        assertEq(_admissionGap(pos), gap, "mark move must not shrink the quote gap");
        assertTrue(pv.unrealizedPnl != paper, "mark move must change paper pnl");
        assertEq(
            PerpAdmissionLogic.admissionPnl(pos, pv.markPrice),
            _admissionParkingGapOnWinner(pos, pv.markPrice) + gap,
            "admission still subtracts the original shortfall"
        );
    }

    function test_adjustTaker_IncreaseAfterLockedInLoss_PreservesGap() public {
        uint256 posId = _lockQuoteLoss(400e6, -int256(SIZE) / 5);
        int256 gap = _admissionGap(position(perp, posId));
        int256 add = int256(SIZE) / 5;
        int256 marginDelta = _minMarginDelta(posId, add);
        _applyAdjust(posId, int128(marginDelta), add);
        assertEq(_admissionGap(position(perp, posId)), gap, "same-side increase must preserve the gap");
    }

    function test_adjustTaker_PartialReduce_SecondReduceDoesNotDoubleCountShortfall() public {
        uint256 posId = _lockQuoteLoss(400e6, -int256(SIZE) / 5);
        Position memory before = position(perp, posId);
        int256 gap1 = _admissionGap(before);
        uint256 oldAbs = before.delta.amount0().abs();

        _applyAdjust(posId, 0, -int256(SIZE) / 10);

        Position memory pos = position(perp, posId);
        int256 scaledQuotes = _scaledLegQuotes(before, oldAbs, pos.delta.amount0().abs());
        assertEq(
            int256(pos.leg0.amount1) + int256(pos.leg1.amount1),
            scaledQuotes,
            "second reduce must not park the shortfall on a leg"
        );
        int256 gap2 = _admissionGap(pos);
        assertLe(gap2, gap1, "original shortfall must remain in the gap");

        PositionPreview memory pv = perp.previewPosition(posId);
        int256 bucket = _negLegBucket(pos, pv.markPrice);
        int256 once = bucket + gap2;
        int256 combined = pv.unrealizedPnl > 0 ? int256(0) : pv.unrealizedPnl;
        int256 expected = once < combined ? once : combined;
        int256 adm = PerpAdmissionLogic.admissionPnl(pos, pv.markPrice);
        assertEq(adm, expected, "current gap is subtracted once");
        assertGt(adm, bucket + gap2 + gap1, "original shortfall is not subtracted a second time");
    }

    function test_adjustTaker_FlipAfterLockedInLoss_DoesNotChargeShortfallTwice() public {
        uint256 posId = _lockQuoteLoss(400e6, -int256(SIZE) / 5);
        Position memory before = position(perp, posId);
        int256 gap = _admissionGap(before);
        int256 marginBefore = int256(uint256(before.margin));
        int256 perpDelta = -int256(before.delta.amount0()) - int256(SIZE);
        int256 marginDelta = _minMarginDelta(posId, perpDelta);

        vm.recordLogs();
        _applyAdjust(posId, int128(marginDelta), perpDelta);
        int256 foldedQuote = _foldedQuoteFromTakerAdjusted(vm.getRecordedLogs());

        Position memory flipped = position(perp, posId);
        assertEq(_admissionGap(flipped), 0, "flip opens a fresh leg");
        assertEq(flipped.leg0.amount0, flipped.delta.amount0(), "single leg equals delta");
        assertEq(flipped.leg0.amount1, flipped.delta.amount1(), "gap 0 after flip");
        assertEq(
            int256(uint256(flipped.margin)),
            marginBefore + marginDelta + foldedQuote,
            "margin already contains the folded quote"
        );

        PositionPreview memory pv = perp.previewPosition(posId);
        assertLt(gap, 0, "flip follows a locked-in loss");
        int256 fresh = pv.unrealizedPnl < 0 ? pv.unrealizedPnl : int256(0);
        assertEq(PerpAdmissionLogic.admissionPnl(flipped, pv.markPrice), fresh, "admission matches the fresh leg");
    }

    function test_adjustTaker_FullClose_PaysRealEquityWithoutGapHaircut() public {
        uint256 posId = _lockQuoteLoss(400e6, -int256(SIZE) / 5);
        Position memory pos = position(perp, posId);
        int256 gap = _admissionGap(pos);
        assertLt(gap, 0, "close must include a locked-in quote loss");

        uint256 beforeBal = USDC.balanceOf(TAKER_1_HOLDER);
        vm.recordLogs();
        _applyAdjust(posId, 0, -int256(pos.delta.amount0()));
        (SwapResult memory sr, int256 funding, uint256 util) = _closePartsFromTakerClosed(vm.getRecordedLogs());

        int256 paid = int256(USDC.balanceOf(TAKER_1_HOLDER) - beforeBal);
        int256 realEquity = int256(uint256(pos.margin)) - funding - int256(util) + int256(pos.delta.amount1())
            + int256(sr.delta.amount1()) - sr.totalFeeAmt;
        assertEq(paid, realEquity, "full close pays real quote equity");
        // `realEquity` already includes the shortfall via delta.amount1. Subtracting `gap` again would pay less.
        assertGt(paid, realEquity + gap, "close must not haircut the locked-in loss a second time");
    }

    function test_liquidateTaker_Partial_LockedInLossStaysInGap() public {
        uint256 posId = _openSplitLong(80e6);
        assertTrue(perp.previewPosition(posId).liquidatable, "mixed legs at the mid mark are liquidatable");

        Position memory before = position(perp, posId);
        uint256 oldAbs = before.delta.amount0().abs();
        uint128 part = uint128(oldAbs / 5);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, part);

        Position memory pos = position(perp, posId);
        int256 scaledQuotes = _scaledLegQuotes(before, oldAbs, pos.delta.amount0().abs());
        assertEq(
            int256(pos.leg0.amount1) + int256(pos.leg1.amount1),
            scaledQuotes,
            "partial liquidation must leave the shortfall in the gap"
        );
        (Position memory kept, int256 gap) = _assertShortfallHiddenOnWinner(posId);
        assertLt(gap, 0, "liquidation shortfall is a negative gap");
        assertTrue(kept.leg0.amount0 != 0, "partial liquidation keeps the position");
    }

    function _seedMaker(Perp market) internal {
        this.fundUsdc(MAKER_1_OPENER, 1000e6);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(market), 1000e6);
        market.openMaker(
            OpenMakerParams({
                holder: MAKER_1_HOLDER,
                margin: 1000e6,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _openTaker(int256 perpDelta, uint128 margin) internal returns (uint256) {
        return _openTakerOn(perp, perpDelta, margin);
    }

    function _openTakerOn(Perp market, int256 perpDelta, uint128 margin) internal returns (uint256 posId) {
        this.fundUsdc(TAKER_1_OPENER, margin);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(market), margin);
        posId = market.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _adjust(uint256 posId, int128 marginDelta, int256 perpDelta)
        internal
        pure
        returns (AdjustTakerParams memory)
    {
        return AdjustTakerParams({
            posId: posId,
            marginDelta: marginDelta,
            perpDelta: perpDelta,
            amt1Limit: perpDelta >= 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            maxTotalFee: type(uint256).max,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
    }

    function _applyAdjust(uint256 posId, int128 marginDelta, int256 perpDelta) internal {
        _applyAdjustOn(perp, posId, marginDelta, perpDelta);
    }

    function _applyAdjustOn(Perp market, uint256 posId, int128 marginDelta, int256 perpDelta) internal {
        if (marginDelta > 0) {
            this.fundUsdc(TAKER_1_HOLDER, uint128(marginDelta));
            vm.startPrank(TAKER_1_HOLDER);
            USDC.safeApprove(address(market), uint128(marginDelta));
        } else {
            vm.startPrank(TAKER_1_HOLDER);
        }
        market.adjustTaker(_adjust(posId, marginDelta, perpDelta));
        vm.stopPrank();
    }

    function _minMarginDelta(uint256 posId, int256 perpDelta) internal returns (int256) {
        return _minMarginDeltaOn(perp, posId, perpDelta);
    }

    function _minMarginDeltaOn(Perp market, uint256 posId, int256 perpDelta) internal returns (int256) {
        int256 lo = -int256(uint256(position(market, posId).margin));
        int256 hi = 500_000e6;
        for (uint256 i; i < 24; ++i) {
            int256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = true;
            if (mid > 0) {
                this.fundUsdc(TAKER_1_HOLDER, uint128(uint256(mid)));
                vm.startPrank(TAKER_1_HOLDER);
                USDC.safeApprove(address(market), uint128(uint256(mid)));
            } else {
                vm.startPrank(TAKER_1_HOLDER);
            }
            try market.adjustTaker(_adjust(posId, int128(mid), perpDelta)) {}
            catch {
                ok = false;
            }
            vm.stopPrank();
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid + 1;
        }
        return hi;
    }

    function _closeThenReopenKeepEquityOn(Perp market, uint256 posId, int256 reopenPerp)
        internal
        returns (uint256 newId, uint256 marginLeft)
    {
        int256 size = position(market, posId).delta.amount0();
        uint256 before = USDC.balanceOf(TAKER_1_HOLDER);
        vm.prank(TAKER_1_HOLDER);
        market.adjustTaker(_adjust(posId, 0, -size));
        uint256 refund = USDC.balanceOf(TAKER_1_HOLDER) - before;

        uint256 lo = MIN_OPENING_MARGIN;
        uint256 hi = refund + 200_000e6;
        if (hi < lo) hi = lo + 200_000e6;
        for (uint256 i; i < 20; ++i) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            this.fundUsdc(TAKER_1_HOLDER, mid);
            vm.startPrank(TAKER_1_HOLDER);
            USDC.safeApprove(address(market), mid);
            bool ok = true;
            try market.openTaker(
                OpenTakerParams({
                    holder: TAKER_1_HOLDER,
                    margin: uint128(mid),
                    perpDelta: reopenPerp,
                    amt1Limit: reopenPerp > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch {
                ok = false;
            }
            vm.stopPrank();
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid + 1;
        }
        this.fundUsdc(TAKER_1_HOLDER, hi);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(market), hi);
        newId = market.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: uint128(hi),
                perpDelta: reopenPerp,
                amt1Limit: reopenPerp > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
        marginLeft = position(market, newId).margin;
    }

    function _crashAndLiquidate(Perp market, uint256 posId) internal {
        updateBeacon(INITIAL_INDEX * 50 / 100);
        market.touch();
        if (!market.previewPosition(posId).liquidatable) {
            updateBeacon(INITIAL_INDEX * 20 / 100);
            market.touch();
        }
        require(market.previewPosition(posId).liquidatable, "not liquidatable");
        uint128 amount = uint128(position(market, posId).delta.amount0().abs());
        vm.prank(LIQUIDATOR);
        market.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, amount);
    }

    function _ammPrice(Perp market) internal view returns (uint256 ammPrice) {
        (,, ammPrice,) = market.poolState();
    }

    function _liftPool(uint256 targetIndex) internal {
        _liftPoolOn(perp, targetIndex);
    }

    function _liftPoolOn(Perp market, uint256 targetIndex) internal {
        while (_ammPrice(market) < targetIndex) {
            this.fundUsdc(TAKER_2_OPENER, ARB_MARGIN);
            vm.startPrank(TAKER_2_OPENER);
            USDC.safeApprove(address(market), ARB_MARGIN);
            try market.openTaker(
                OpenTakerParams({
                    holder: TAKER_2_HOLDER,
                    margin: ARB_MARGIN,
                    perpDelta: int256(SIZE),
                    amt1Limit: MAX_AMT1_IN,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch {
                vm.stopPrank();
                break;
            }
            vm.stopPrank();
        }
    }

    function _dropPool(uint256 targetIndex) internal {
        _dropPoolOn(perp, targetIndex);
    }

    function _dropPoolOn(Perp market, uint256 targetIndex) internal {
        while (_ammPrice(market) > targetIndex) {
            this.fundUsdc(TAKER_2_OPENER, ARB_MARGIN);
            vm.startPrank(TAKER_2_OPENER);
            USDC.safeApprove(address(market), ARB_MARGIN);
            try market.openTaker(
                OpenTakerParams({
                    holder: TAKER_2_HOLDER,
                    margin: ARB_MARGIN,
                    perpDelta: -int256(SIZE),
                    amt1Limit: MIN_AMT1_OUT,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch {
                vm.stopPrank();
                break;
            }
            vm.stopPrank();
        }
    }

    function _swapResultFromTakerAdjusted(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerAdjusted.selector) {
                (,, sr,,,) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256, int256));
                return sr;
            }
        }
        revert("TakerAdjusted not found");
    }

    /// @dev Cheap leg at the initial index, expensive leg after the pool is lifted, then the mark is set between
    /// them and the AMM is dropped below the blended entry so a reduce locks a quote loss.
    function _openSplitLong(uint128 openMargin) internal returns (uint256 posId) {
        posId = _openTaker(int256(SIZE), openMargin);
        updateBeacon(HIGH_INDEX);
        _nudgeAmm(HIGH_INDEX);
        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));
        updateBeacon(MID_INDEX);
        _nudgeAmm(LOW_AMM);
    }

    /// @dev Moves the AMM to `target` with clips large enough to finish inside the test gas limit.
    /// A clip that would leave the impact band is halved and retried.
    function _nudgeAmm(uint256 target) internal {
        int256 clip = int256(400e6);
        uint128 margin = 40_000e6;
        bool up = _ammPrice(perp) < target;
        for (uint256 i; i < 80; ++i) {
            uint256 amm = _ammPrice(perp);
            if (up ? amm >= target : amm <= target) return;
            int256 perpDelta = up ? clip : -clip;
            this.fundUsdc(TAKER_2_OPENER, margin);
            vm.startPrank(TAKER_2_OPENER);
            USDC.safeApprove(address(perp), margin);
            try perp.openTaker(
                OpenTakerParams({
                    holder: TAKER_2_HOLDER,
                    margin: margin,
                    perpDelta: perpDelta,
                    amt1Limit: up ? MAX_AMT1_IN : MIN_AMT1_OUT,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {
                vm.stopPrank();
            } catch {
                vm.stopPrank();
                clip /= 2;
                if (clip == 0) return;
            }
        }
    }

    function _lockQuoteLoss(uint128 openMargin, int256 reduceBy) internal returns (uint256 posId) {
        posId = _openSplitLong(openMargin);
        Position memory before = position(perp, posId);
        uint256 oldAbs = before.delta.amount0().abs();
        _applyAdjust(posId, 0, reduceBy);
        Position memory pos = position(perp, posId);
        int256 scaledQuotes = _scaledLegQuotes(before, oldAbs, pos.delta.amount0().abs());
        assertEq(
            int256(pos.leg0.amount1) + int256(pos.leg1.amount1),
            scaledQuotes,
            "negative residual must stay off both legs"
        );
    }

    function _assertShortfallHiddenOnWinner(uint256 posId) internal view returns (Position memory pos, int256 gap) {
        pos = position(perp, posId);
        gap = _admissionGap(pos);
        assertLt(gap, -1e6, "shortfall must exceed the withdraw search grain");
        uint256 mark = perp.previewPosition(posId).markPrice;
        int256 p0 = pos.leg0.amount0 == 0 ? int256(0) : _quotePnl(pos.leg0.amount0, pos.leg0.amount1, mark);
        int256 p1 = pos.leg1.amount0 == 0 ? int256(0) : _quotePnl(pos.leg1.amount0, pos.leg1.amount1, mark);
        assertTrue((p0 >= 0 && p1 < 0) || (p1 >= 0 && p0 < 0), "one winning leg and one losing leg");
        int256 winner = p0 >= p1 ? p0 : p1;
        assertGe(winner + gap, 0, "parking the shortfall on the winner would hide it");
        assertEq(
            PerpAdmissionLogic.admissionPnl(pos, mark),
            _admissionParkingGapOnWinner(pos, mark) + gap,
            "admission is lower by the full shortfall"
        );
    }

    function _admissionGap(Position memory pos) internal pure returns (int256) {
        return int256(pos.delta.amount1()) - int256(pos.leg0.amount1) - int256(pos.leg1.amount1);
    }

    function _quotePnl(int128 amount0, int128 amount1, uint256 mark) internal pure returns (int256) {
        return int256(amount0).sFullMulDiv(int256(mark), Q96, false) + int256(amount1);
    }

    function _negLegBucket(Position memory pos, uint256 mark) internal pure returns (int256 bucket) {
        if (pos.leg0.amount0 != 0) {
            int256 p0 = _quotePnl(pos.leg0.amount0, pos.leg0.amount1, mark);
            if (p0 < 0) bucket += p0;
        }
        if (pos.leg1.amount0 != 0) {
            int256 p1 = _quotePnl(pos.leg1.amount0, pos.leg1.amount1, mark);
            if (p1 < 0) bucket += p1;
        }
    }

    /// @dev What admission would be if the negative gap were copied onto the higher-PnL leg.
    function _admissionParkingGapOnWinner(Position memory pos, uint256 mark) internal pure returns (int256) {
        int256 gap = _admissionGap(pos);
        int256 p0 = pos.leg0.amount0 == 0 ? int256(0) : _quotePnl(pos.leg0.amount0, pos.leg0.amount1, mark);
        int256 p1 = pos.leg1.amount0 == 0 ? int256(0) : _quotePnl(pos.leg1.amount0, pos.leg1.amount1, mark);
        Position memory parked = pos;
        if (parked.leg1.amount0 == 0 || (parked.leg0.amount0 != 0 && p0 >= p1)) {
            parked.leg0.amount1 = int128(int256(parked.leg0.amount1) + gap);
        } else {
            parked.leg1.amount1 = int128(int256(parked.leg1.amount1) + gap);
        }
        return PerpAdmissionLogic.admissionPnl(parked, mark);
    }

    function _scaledLegQuotes(Position memory before, uint256 oldAbs, uint256 targetAbs)
        internal
        pure
        returns (int256)
    {
        return int256(_scaleQuote(before.leg0.amount1, targetAbs, oldAbs))
            + int256(_scaleQuote(before.leg1.amount1, targetAbs, oldAbs));
    }

    function _scaleQuote(int128 quote, uint256 num, uint256 den) internal pure returns (int128) {
        if (quote == 0 || num == 0) return 0;
        if (quote > 0) return int128(int256(uint256(uint128(quote)).fullMulDiv(num, den)));
        return -int128(int256(uint256(uint128(-quote)).fullMulDiv(num, den)));
    }

    function _perpWith(FlatFees fees, PriceImpact impact) internal returns (Perp market) {
        Modules memory m = modules;
        m.fees = fees;
        m.priceImpact = impact;
        market = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                m,
                EMA_WINDOW,
                LATENCY,
                keccak256(abi.encode(address(fees), address(impact))),
                openWithdrawalConfig()
            )
        );
        _seedMaker(market);
    }

    /// @dev Minimum net USDC the trader must add. Negative means the path pays them.
    function _closeOpenNetCash(Perp market, uint256 posId, int256 reopenPerp) internal returns (int256) {
        int256 size = position(market, posId).delta.amount0();
        uint256 before = USDC.balanceOf(TAKER_1_HOLDER);
        vm.prank(TAKER_1_HOLDER);
        market.adjustTaker(_adjust(posId, 0, -size));
        uint256 refund = USDC.balanceOf(TAKER_1_HOLDER) - before;
        uint256 deposit = _minOpenMargin(market, reopenPerp);
        return int256(deposit) - int256(refund);
    }

    function _minOpenMargin(Perp market, int256 perpDelta) internal returns (uint256) {
        uint256 lo = MIN_OPENING_MARGIN;
        uint256 hi = 500_000e6;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            this.fundUsdc(TAKER_1_HOLDER, mid);
            vm.startPrank(TAKER_1_HOLDER);
            USDC.safeApprove(address(market), mid);
            bool ok = true;
            try market.openTaker(
                OpenTakerParams({
                    holder: TAKER_1_HOLDER,
                    margin: uint128(mid),
                    perpDelta: perpDelta,
                    amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch {
                ok = false;
            }
            vm.stopPrank();
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid + 1;
        }
        return hi;
    }

    function _minMarginDeltaExact(Perp market, uint256 posId, int256 perpDelta) internal returns (int256) {
        int256 lo = -int256(uint256(position(market, posId).margin));
        int256 hi = 500_000e6;
        while (lo < hi) {
            int256 mid = lo + (hi - lo) / 2;
            if (_adjustSucceeds(market, posId, mid, perpDelta)) hi = mid;
            else lo = mid + 1;
        }
        return hi;
    }

    function _adjustSucceeds(Perp market, uint256 posId, int256 marginDelta, int256 perpDelta)
        internal
        returns (bool ok)
    {
        uint256 snap = vm.snapshotState();
        if (marginDelta > 0) {
            this.fundUsdc(TAKER_1_HOLDER, uint256(marginDelta));
            vm.startPrank(TAKER_1_HOLDER);
            USDC.safeApprove(address(market), uint256(marginDelta));
        } else {
            vm.startPrank(TAKER_1_HOLDER);
        }
        try market.adjustTaker(_adjust(posId, int128(marginDelta), perpDelta)) {
            ok = true;
        } catch {
            ok = false;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    /// @dev How much extra fill the pro-rata split would exclude versus the new leg's own mark value.
    /// An increase's new leg is the whole swap, so this is zero. A flip's new leg prints later than the average.
    function _proRataSlack(Perp market, uint256 posId, int256 perpDelta) internal returns (uint256) {
        uint256 snap = vm.snapshotState();
        Position memory start = position(market, posId);
        uint256 mark = market.previewPosition(posId).markPrice;
        vm.recordLogs();
        _applyAdjustOn(market, posId, 200_000e6, perpDelta);
        int256 folded = _foldedQuoteFromTakerAdjusted(vm.getRecordedLogs());
        Position memory end = position(market, posId);
        vm.revertToState(snap);

        int128 startPerp = start.delta.amount0();
        int128 endPerp = end.delta.amount0();
        bool flipped = startPerp != 0 && endPerp != 0 && (startPerp < 0) != (endPerp < 0);
        int256 netAmount0 = int256(endPerp) - int256(startPerp);
        int256 netAmount1 = flipped
            ? folded - int256(start.delta.amount1()) + int256(end.delta.amount1())
            : int256(end.delta.amount1()) - int256(start.delta.amount1());
        uint256 newExposure = flipped ? endPerp.abs() : netAmount0.abs();
        uint256 swapAbs = netAmount0.abs();

        int256 swapValue = netAmount0.sFullMulDiv(int256(mark), Q96, false) + netAmount1;
        int256 proRata = swapValue.sFullMulDiv(int256(newExposure), swapAbs, false);
        int256 exact = flipped
            ? _quotePnl(endPerp, end.delta.amount1(), mark)
            : netAmount0.sFullMulDiv(int256(mark), Q96, false) + netAmount1;
        int256 proRataGain = proRata > 0 ? proRata : int256(0);
        int256 exactGain = exact > 0 ? exact : int256(0);
        if (proRataGain <= exactGain) return 0;
        return uint256(proRataGain - exactGain);
    }

    /// @dev Close fee, then the fee to open `reopenPerp` from that post-close pool. Restores state.
    function _flipHopFees(Perp market, uint256 posId, int256 reopenPerp)
        internal
        returns (int256 closeFee, int256 openFee)
    {
        uint256 snap = vm.snapshotState();
        int256 size = position(market, posId).delta.amount0();
        vm.recordLogs();
        vm.prank(TAKER_1_HOLDER);
        market.adjustTaker(_adjust(posId, 0, -size));
        (SwapResult memory closeSr,,) = _closePartsFromTakerClosed(vm.getRecordedLogs());
        closeFee = closeSr.totalFeeAmt;

        uint128 margin = 400e6;
        this.fundUsdc(TAKER_1_HOLDER, margin);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(market), margin);
        vm.recordLogs();
        market.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: margin,
                perpDelta: reopenPerp,
                amt1Limit: reopenPerp > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
        openFee = _openFeeFromTakerOpened(vm.getRecordedLogs());
        vm.revertToState(snap);
    }

    /// @dev `expectImpactOrFee` selects the revert the two flip guards use. Fee caps are checked after both hops,
    /// so the expectation has to sit on `adjustTaker` itself, not on the approval in front of it.
    function _expectFlipRevert(Perp market, uint256 posId, uint256 maxFee, bytes4 revertSelector) internal {
        int128 marginDelta = 100e6;
        this.fundUsdc(TAKER_1_HOLDER, uint128(marginDelta));
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(market), uint128(marginDelta));
        AdjustTakerParams memory p = _adjust(posId, marginDelta, 2 * int256(SIZE));
        p.maxTotalFee = maxFee;
        if (revertSelector != bytes4(0)) vm.expectRevert(revertSelector);
        market.adjustTaker(p);
        vm.stopPrank();
    }

    function _openFeeFromTakerOpened(Vm.Log[] memory logs) internal pure returns (int256 fee) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerOpened.selector) {
                (,, SwapResult memory sr) = abi.decode(logs[i].data, (uint256, uint128, SwapResult));
                return sr.totalFeeAmt;
            }
        }
        revert("TakerOpened not found");
    }

    function _foldedQuoteFromTakerAdjusted(Vm.Log[] memory logs) internal pure returns (int256 foldedQuote) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerAdjusted.selector) {
                (,,,,, foldedQuote) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256, int256));
                return foldedQuote;
            }
        }
        revert("TakerAdjusted not found");
    }

    function _closePartsFromTakerClosed(Vm.Log[] memory logs)
        internal
        pure
        returns (SwapResult memory sr, int256 funding, uint256 util)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (,, sr, funding, util) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256));
                return (sr, funding, util);
            }
        }
        revert("TakerClosed not found");
    }
}
