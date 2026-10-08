// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {Errors} from "src/libraries/Errors.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FlatFees, FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev A taker adjustment cannot net a loss against a fill that beats the mark. A flip settles as close-then-open on
/// the same posId; an increase, partial reduce, or partial liquidation moves the loss such a fill could hide from the
/// quote leg into margin (QuoteFolded), leaving equity unchanged.
contract QuoteFoldTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    int256 internal constant SIZE = 10e6;

    Perp internal perp;
    PriceImpact internal impact;

    function setUp() public override {
        super.setUp();
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        impact = new PriceImpact(CORE_OWNER, 0.02e18);
        modules.priceImpact = impact;
        modules.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        modules.marginRatios = new FlatMarginRatios(0, 0, 0, 0.1e6, 0.07e6, 0.04e6);
        perp = _market(PERP_SALT);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                        FLIP
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The issue's case: closing the short realizes a loss while buying is still below the mark. The flip needs
    /// exactly the cash that closing and reopening needs, and leaves the same position.
    function test_adjustTaker_Flip_SettlesAsCloseThenOpen() public {
        uint256 posId = _open(perp, -SIZE, 60e6);
        updateBeacon(INITIAL_INDEX * 108 / 100);
        _movePool(perp, INITIAL_INDEX * 104 / 100);
        assertLt(_assertFlipIsCloseThenOpen(perp, posId, SIZE), 0, "closed leg must realize a loss");
    }

    /// @dev A realized gain on the closed leg backs the new one, as it would after a close, with fees charged per swap
    /// and funding accrued: a flip is never stricter than close-then-open either.
    function test_adjustTaker_Flip_SettlesAsCloseThenOpen_GainFeesFunding() public {
        modules.fees = new FlatFees(0.001e6, 0.001e6, 0.005e6, 0, 0, 0);
        Perp taxed = _market("taxed");
        uint256 posId = _open(taxed, -SIZE, 60e6);
        updateBeacon(INITIAL_INDEX * 95 / 100);
        _movePool(taxed, INITIAL_INDEX * 94 / 100);
        vm.warp(block.timestamp + 1 hours);
        assertGt(_assertFlipIsCloseThenOpen(taxed, posId, SIZE * 4 / 10), 0, "closed leg must realize a gain");
    }

    /// @dev maxTotalFee and amt1Limit bound both swaps of a flip together, as they bound one swap.
    function test_adjustTaker_Flip_LimitsSpanBothSwaps() public {
        modules.fees = new FlatFees(0, 0, 0.02e6, 0, 0, 0);
        Perp taxed = _market("taxed");
        uint256 posId = _open(taxed, -SIZE, 400e6);
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        _adjust(taxed, posId, 0, 2 * SIZE);
        (, SwapResult memory sr) = _fold(vm.getRecordedLogs(), posId);
        vm.revertToState(snap);

        AdjustTakerParams memory p = _params(posId, 0, 2 * SIZE);
        p.maxTotalFee = uint256(sr.totalFeeAmt) - 1;
        _expectRevert(taxed, p, Errors.MaxTotalFeeExceeded.selector);
        p.maxTotalFee = type(uint256).max;
        p.amt1Limit = uint256(-int256(sr.delta.amount1())) - 1;
        _expectRevert(taxed, p, Errors.MaxAmtExceeded.selector);
    }

    /// @dev The open swap is held to the pre-trade band, so a flip cannot finish beyond it.
    function test_adjustTaker_Flip_RevertsBeyondPreTradeBand() public {
        uint256 posId = _open(perp, -SIZE, 60e6);
        // Wide enough for the close swap to return to the mark, too narrow for the open swap past it.
        vm.prank(CORE_OWNER);
        impact.setPriceImpactBound(0.00005e18);
        _expectRevert(perp, _params(posId, 0, 2 * SIZE), Errors.PriceImpactTooHigh.selector);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INCREASE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The issue's same-side case: an add filled below the mark still covers the existing leg's mark loss, in one
    /// call or when the withdrawal follows in a later call.
    function test_adjustTaker_Increase_ChargesExistingMarkLoss() public {
        uint256 posId = _dippedLong();
        int256 pnl = perp.previewPosition(posId).unrealizedPnl;
        assertLt(pnl, 0, "existing leg must be under water");
        // A fresh position of the combined size needs its own margin; the existing one brings margin less its loss.
        int256 cash =
            int256(uint256(_minOpenMargin(perp, 2 * SIZE))) - int256(uint256(position(perp, posId).margin)) - pnl;
        assertEq(_minMarginDelta(perp, posId, SIZE), cash, "one call");

        vm.recordLogs();
        _adjust(perp, posId, cash + 100e6, SIZE);
        (int256 folded,) = _fold(vm.getRecordedLogs(), posId);
        assertEq(folded, pnl, "fold != existing mark loss");
        assertEq(_minMarginDelta(perp, posId, 0), -100e6, "later withdrawal");
    }

    /// @dev The mirror: an existing paper gain cannot absorb an add filled above the mark.
    function test_adjustTaker_Increase_ChargesFillLossAgainstPaperGain() public {
        uint256 posId = _open(perp, SIZE, 80e6);
        updateBeacon(INITIAL_INDEX * 106 / 100);
        _movePool(perp, INITIAL_INDEX * 1075 / 1000);
        PositionPreview memory pv = perp.previewPosition(posId);
        assertGt(pv.unrealizedPnl, 0, "existing leg must be in profit");
        // The add pays for itself as a fresh position would; the existing one only lends margin above its own need.
        int256 excess = int256(uint256(position(perp, posId).margin)) - int256(pv.value.fullMulDivUp(0.1e6, E6));
        int256 cash = _minMarginDelta(perp, posId, SIZE);
        assertApproxEqAbs(cash, int256(uint256(_minOpenMargin(perp, SIZE))) - excess, 1, "add must cover its fill");

        vm.recordLogs();
        _adjust(perp, posId, cash, SIZE);
        (int256 folded, SwapResult memory sr) = _fold(vm.getRecordedLogs(), posId);
        (, int256 fillPnl) = PerpLogic.valPnl(sr.delta, pv.markPrice);
        assertLt(fillPnl, 0, "add must fill above the mark");
        assertEq(folded, fillPnl, "fold != the add's mark loss");
    }

    /// @dev Nothing to hide, nothing folds: an add whose fill and existing leg both gain or both lose at the mark,
    /// margin-only calls, and a full close.
    function test_adjustTaker_NoFoldWithoutOffsettingLegs() public {
        uint256 posId = _open(perp, SIZE, 200e6);
        updateBeacon(INITIAL_INDEX * 106 / 100);
        _assertNoFold(posId, 0, SIZE); // both gain: the leg is in profit and the pool lags below the mark
        updateBeacon(INITIAL_INDEX);
        _assertNoFold(posId, 0, SIZE); // both lose: the leg and the add bought above the mark
        _assertNoFold(posId, 10e6, 0);
        _assertNoFold(posId, -10e6, 0);
        _assertNoFold(posId, 0, -3 * SIZE);
    }

    /*//////////////////////////////////////////////////////////////////////////
                           PARTIAL REDUCE AND LIQUIDATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Selling below the entry while the kept slice is a paper gain locks in a loss that gain would otherwise
    /// hide. Each reduce folds only its own slice, and a later flip still settles as close-then-open.
    function test_adjustTaker_PartialReduce_FoldsLockedInLoss() public {
        vm.prank(CORE_OWNER);
        impact.setPriceImpactBound(0.1e18);
        uint256 posId = _open(perp, SIZE, 80e6);
        updateBeacon(INITIAL_INDEX * 110 / 100);
        _movePool(perp, INITIAL_INDEX * 996 / 1000);
        _assertSliceFolds(posId, 3e6, false);
        _assertSliceFolds(posId, 2e6, false);
        assertGt(perp.previewPosition(posId).unrealizedPnl, 0, "kept slice must still be a paper gain");
        _assertFlipIsCloseThenOpen(perp, posId, -SIZE * 12 / 10);
    }

    /// @dev A partial liquidation folds its slice's locked-in loss like a voluntary reduce.
    function test_liquidateTaker_Partial_FoldsLockedInLoss() public {
        uint256 posId = _dippedLong();
        assertTrue(perp.previewPosition(posId).liquidatable, "position must be liquidatable");
        _assertSliceFolds(posId, 3e6, true);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Flips `posId` to `target` and compares it with closing, then opening `target` fresh, from the same state:
    /// same cash, position, and funding base, with the closed position's realized PnL folded. Returns that fold.
    function _assertFlipIsCloseThenOpen(Perp market, uint256 posId, int256 target) internal returns (int256 folded) {
        int256 oldQuote = position(market, posId).delta.amount1();
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        uint256 refund = _close(market, posId);
        (, SwapResult memory closeSr) = _fold(vm.getRecordedLogs(), posId);
        folded = oldQuote + closeSr.delta.amount1();
        uint128 deposit = _minOpenMargin(market, target);
        Position memory fresh = position(market, _open(market, target, deposit));
        int256 freshBase = market.fundingState().baseX96;
        vm.revertToState(snap);

        int256 perpDelta = target - position(market, posId).delta.amount0();
        int256 cash = int256(uint256(deposit)) - int256(refund);
        assertEq(_minMarginDelta(market, posId, perpDelta), cash, "flip cash != close-then-open cash");
        vm.recordLogs();
        _adjust(market, posId, cash, perpDelta);
        (int256 got,) = _fold(vm.getRecordedLogs(), posId);
        assertEq(got, folded, "fold != closed position's realized PnL");
        Position memory flipped = position(market, posId);
        assertEq(BalanceDelta.unwrap(flipped.delta), BalanceDelta.unwrap(fresh.delta), "delta");
        assertEq(flipped.margin, fresh.margin, "margin");
        assertEq(market.fundingState().baseX96, freshBase, "funding base");
    }

    /// @dev Sells `amount` perps of a long below its entry, by reduce or partial liquidation: the slice's loss against
    /// the average entry, rounded against the position, moves from quote to margin without changing equity.
    function _assertSliceFolds(uint256 posId, uint128 amount, bool liquidate) internal {
        Position memory before = position(perp, posId);
        vm.recordLogs();
        if (liquidate) {
            vm.prank(LIQUIDATOR);
            perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, amount);
        } else {
            _adjust(perp, posId, 0, -int256(uint256(amount)));
        }
        (int256 folded, SwapResult memory sr) = _fold(vm.getRecordedLogs(), posId);
        int256 lockedIn = sr.delta.amount1() + before.delta.amount1() * int256(uint256(amount)) / before.delta.amount0();
        assertLt(lockedIn, 0, "slice must sell below its entry");
        assertApproxEqAbs(folded, lockedIn, 1, "fold != locked-in loss");
        PositionPreview memory pv = perp.previewPosition(posId);
        (, int256 pnl) = PerpLogic.valPnl(before.delta + sr.delta, pv.markPrice);
        assertEq(pv.equity, int256(uint256(before.margin)) + pnl, "fold changed equity");
    }

    function _assertNoFold(uint256 posId, int256 marginDelta, int256 perpDelta) internal {
        vm.recordLogs();
        _adjust(perp, posId, marginDelta, perpDelta);
        (int256 folded,) = _fold(vm.getRecordedLogs(), posId);
        assertEq(folded, 0, "unexpected fold");
    }

    /// @dev A long opened at the index; the index then drops 8% and sellers push the pool below the mark, so the leg
    /// is under water, the position liquidatable, and buying beats the mark.
    function _dippedLong() internal returns (uint256 posId) {
        posId = _open(perp, SIZE, 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _movePool(perp, INITIAL_INDEX * 905 / 1000);
    }

    /// @dev One whale trade moves the pool to `price`; the single seeded range keeps liquidity constant.
    function _movePool(Perp market, uint256 price) internal {
        (, uint160 sqrtPrice,, uint128 liquidity) = market.poolState();
        uint160 target = uint160(price.mulSqrt(Q96));
        int256 perps = int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, target, liquidity, false));
        _fund(market, TAKER_2_OPENER, 200_000e6);
        market.openTaker(_openParams(TAKER_2_HOLDER, 200_000e6, target > sqrtPrice ? perps : -perps));
        vm.stopPrank();
    }

    /// @dev `posId`'s QuoteFolded amount, zero when none, and its TakerAdjusted or TakerClosed swap result.
    function _fold(Vm.Log[] memory logs, uint256 posId) internal pure returns (int256 folded, SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            bytes32 topic = logs[i].topics[0];
            bool swapEvent = topic == IPerp.TakerAdjusted.selector || topic == IPerp.TakerClosed.selector;
            if (topic != IPerp.QuoteFolded.selector && !swapEvent) continue;
            uint256 eventPosId = swapEvent ? uint256(logs[i].topics[1]) : abi.decode(logs[i].data, (uint256));
            if (eventPosId != posId) continue;
            if (swapEvent) {
                (, sr,,,,) = abi.decode(logs[i].data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
            } else {
                (, folded) = abi.decode(logs[i].data, (uint256, int256));
            }
        }
    }

    /// @dev Smallest marginDelta, negative for a withdrawal, with which the adjustment succeeds.
    function _minMarginDelta(Perp market, uint256 posId, int256 perpDelta) internal returns (int256 lo) {
        lo = -1_000_000e6;
        int256 hi = 1_000_000e6;
        while (lo < hi) {
            int256 mid = lo + (hi - lo) / 2;
            bytes memory data = abi.encodeCall(Perp.adjustTaker, (_params(posId, mid, perpDelta)));
            if (_succeeds(market, TAKER_1_HOLDER, mid > 0 ? uint256(mid) : 0, data)) hi = mid;
            else lo = mid + 1;
        }
    }

    /// @dev Smallest margin a fresh position of `perpDelta` opens with.
    function _minOpenMargin(Perp market, int256 perpDelta) internal returns (uint128 lo) {
        lo = MIN_OPENING_MARGIN;
        uint128 hi = 1_000_000e6;
        while (lo < hi) {
            uint128 mid = lo + (hi - lo) / 2;
            bytes memory data = abi.encodeCall(Perp.openTaker, (_openParams(TAKER_1_HOLDER, mid, perpDelta)));
            if (_succeeds(market, TAKER_1_OPENER, mid, data)) hi = mid;
            else lo = mid + 1;
        }
    }

    function _succeeds(Perp market, address caller, uint256 funds, bytes memory data) internal returns (bool ok) {
        uint256 snap = vm.snapshotState();
        _fund(market, caller, funds);
        (ok,) = address(market).call(data);
        vm.stopPrank();
        vm.revertToState(snap);
    }

    /// @dev A market with one wide maker range, so liquidity is constant at every price these tests reach.
    function _market(bytes32 salt) internal returns (Perp market) {
        market = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
        _fund(market, MAKER_1_OPENER, 1000e6);
        market.openMaker(
            OpenMakerParams(MAKER_1_HOLDER, 1000e6, 30_000, 48_000, 1e12, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
        vm.stopPrank();
    }

    function _open(Perp market, int256 perpDelta, uint128 margin) internal returns (uint256 posId) {
        _fund(market, TAKER_1_OPENER, margin);
        posId = market.openTaker(_openParams(TAKER_1_HOLDER, margin, perpDelta));
        vm.stopPrank();
    }

    function _adjust(Perp market, uint256 posId, int256 marginDelta, int256 perpDelta) internal {
        _fund(market, TAKER_1_HOLDER, marginDelta > 0 ? uint256(marginDelta) : 0);
        market.adjustTaker(_params(posId, marginDelta, perpDelta));
        vm.stopPrank();
    }

    function _close(Perp market, uint256 posId) internal returns (uint256 refund) {
        uint256 balance = USDC.balanceOf(TAKER_1_HOLDER);
        _adjust(market, posId, 0, -position(market, posId).delta.amount0());
        refund = USDC.balanceOf(TAKER_1_HOLDER) - balance;
    }

    function _expectRevert(Perp market, AdjustTakerParams memory p, bytes4 selector) internal {
        vm.startPrank(TAKER_1_HOLDER);
        vm.expectRevert(selector);
        market.adjustTaker(p);
        vm.stopPrank();
    }

    /// @dev Funds and approves `amount`, if any, and starts pranking `who`; the caller stops the prank.
    function _fund(Perp market, address who, uint256 amount) internal {
        if (amount != 0) deal(USDC, who, amount);
        vm.startPrank(who);
        if (amount != 0) USDC.safeApprove(address(market), amount);
    }

    function _openParams(address holder, uint128 margin, int256 perpDelta)
        internal
        pure
        returns (OpenTakerParams memory)
    {
        return OpenTakerParams(
            holder, margin, perpDelta, perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT, type(uint256).max, EXPIRE_AFTER
        );
    }

    function _params(uint256 posId, int256 marginDelta, int256 perpDelta)
        internal
        pure
        returns (AdjustTakerParams memory)
    {
        return AdjustTakerParams(
            posId,
            int128(marginDelta),
            perpDelta,
            perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            type(uint256).max,
            false,
            EXPIRE_AFTER
        );
    }
}
