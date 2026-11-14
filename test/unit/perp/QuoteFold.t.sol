// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IFees } from "src/interfaces/modules/IFees.sol";
import { E6, Q96, USDC, WAD } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    AdjustTakerParams,
    Cumulatives,
    FeeFund,
    Modules,
    OpenInterest,
    Position,
    PositionPreview,
    PricePair,
    SolvencyState,
    SwapResult,
    Taker
} from "src/libraries/Structs.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Base } from "./../../Base.sol";
import { PoolPriceBeacon } from "./../../mocks/Beacon.sol";
import { FlatFees, SnapshotFees } from "./../../mocks/Fees.sol";
import { IPerpMock } from "./../../mocks/IPerpMock.sol";
import { FlatMarginRatios } from "./../../mocks/MarginRatios.sol";
import { SpotIndexPricing } from "./../../mocks/Pricing.sol";
import { TakerActionExpected } from "./../../utils/TakerActionExpected.sol";

/// @dev A taker adjustment cannot net a loss against a fill that beats the mark. A flip settles as close-then-open on
/// the same posId; an increase, partial reduce, or partial liquidation moves the loss such a fill could hide from the
/// quote leg into margin (QuoteFolded), leaving equity unchanged.
contract QuoteFoldTest is Base {
    using SafeCastLib for *;
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct FlipExpected {
        Position position;
        SwapResult swap;
        int256 funding;
        uint256 utilization;
        int256 base;
        OpenInterest oi;
        FeeFund fees;
        SolvencyState solvency;
        uint256 perpBalance;
        uint256 holderBalance;
    }

    struct FrozenFlipExpected {
        Position oldPosition;
        Position position;
        PositionPreview preview;
        PricePair emas;
        SwapResult swap;
        FeeFund funds;
        SolvencyState solvency;
        uint24[3] rates;
        int256 cash;
        uint256 marketBalance;
        uint256 walletBalance;
    }

    int256 internal constant SIZE = 10e6;

    // the single wide maker range of every market here, so liquidity is constant at every price the tests reach
    int24 internal constant WIDE_TICK_LOWER = 30_000;
    int24 internal constant WIDE_TICK_UPPER = 48_000;
    uint128 internal constant WIDE_LIQUIDITY = 1e12;
    uint128 internal constant WIDE_MAKER_MARGIN = 1000e6;

    /// @dev Margin of the trade that moves the pool to a target price.
    uint128 internal constant POOL_MOVER_MARGIN = 200_000e6;

    PriceImpact internal impact;

    function setUp() public override {
        super.setUp();
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        impact = new PriceImpact(users.owner, PRODUCTION_PRICE_IMPACT_BOUND);
        vm.label(address(impact), "impact");
        perp = _createWideRangePerp(new FlatFees(0, 0, 0, 0, 0, 0));
    }

    // Reverts

    /// @dev The open swap is held to the pre-trade band, so a flip cannot finish beyond it.
    function test_adjustTaker_Reverts_Flip_BeyondPreTradeBand() public {
        uint256 posId = openTaker(takerParams(users.taker2, 60e6, -SIZE, type(uint256).max));
        // Wide enough for the close swap to return to the mark, too narrow for the open swap past it.
        vm.prank(users.owner);
        impact.setPriceImpactBound(0.00005e18);
        _expectAdjustRevert(
            perp, users.taker2, adjustTakerParams(posId, 0, 2 * SIZE), Errors.PriceImpactTooHigh.selector
        );
    }

    // Happy paths

    /// @dev The issue's case: closing the short realizes a loss while buying is still below the mark. The flip needs
    /// exactly the cash that closing and reopening needs, and leaves the same position.
    function test_adjustTaker_Flip_SettlesAsCloseThenOpen() public {
        uint256 posId = openTaker(takerParams(users.taker2, 60e6, -SIZE, type(uint256).max));
        updateBeacon(INITIAL_INDEX * 108 / 100);
        _movePool(perp, INITIAL_INDEX * 104 / 100);
        assertLt(_assertFlipIsCloseThenOpen(perp, users.taker2, posId, SIZE, 54e6), 0, "closed leg must realize a loss");
    }

    /// @dev A realized gain on the closed leg backs the new one, as it would after a close, with fees charged per swap
    /// and funding accrued: a flip is never stricter than close-then-open either.
    function test_adjustTaker_Flip_SettlesAsCloseThenOpen_GainFeesFunding() public {
        IPerpMock taxed = _createWideRangePerp(new FlatFees(0.001e6, 0.001e6, 0.005e6, 0.01e18, 0.02e18, 0));
        uint256 posId = openTaker(taxed, takerParams(users.taker2, 60e6, -SIZE, type(uint256).max));
        updateBeacon(INITIAL_INDEX * 95 / 100);
        _movePool(taxed, INITIAL_INDEX * 94 / 100);
        vm.warp(block.timestamp + 1 hours);
        assertGt(taxed.previewPosition(posId).pendingUtil, 0, "old short interval must be payable");
        assertGt(
            _assertFlipIsCloseThenOpen(taxed, users.taker2, posId, SIZE * 4 / 10, 20_142_693),
            0,
            "closed leg must realize a gain"
        );
    }

    function test_adjustTaker_Flip_FreezesEconomicInputsAcrossMovingPool() public {
        SnapshotFees snapshotFees = new SnapshotFees();
        vm.label(address(snapshotFees), "SnapshotFees");
        IPerpMock target = _createWideRangePerp(snapshotFees);
        {
            PoolPriceBeacon beacon = new PoolPriceBeacon(IPerp(address(target)));
            SpotIndexPricing pricingModule = new SpotIndexPricing();
            vm.label(address(beacon), "PoolPriceBeacon");
            vm.label(address(pricingModule), "SpotIndexPricing");
            vm.startPrank(address(governor));
            target.setBeacon(beacon);
            target.setPricingModule(pricingModule);
            vm.stopPrank();
        }
        uint256 id = openTaker(target, takerParams(users.taker2, 200e6, -SIZE, type(uint256).max));
        skip(1 hours);
        FrozenFlipExpected memory e;
        e.oldPosition = target.positions(id);
        e.preview = target.previewPosition(id);
        e.funds = target.feeFund();
        e.solvency = target.solvencyState();
        e.marketBalance = USDC.balanceOf(address(target));
        e.walletBalance = USDC.balanceOf(users.taker2);
        (,, uint256 spot,) = target.poolState();
        assertEq(e.preview.markPrice, spot);
        uint256 snapshot = vm.snapshotState();
        {
            SwapResult memory closeSr;
            {
                PricePair memory oldEmas = target.emas();
                uint256 alpha = uint256(
                    FixedPointMathLib.expWad(
                        -int256((block.timestamp - target.rates().lastTouch) * WAD / target.emaWindow())
                    )
                );
                e.emas = PricePair(
                    uint128((oldEmas.ammPrice * alpha + spot * (WAD - alpha)) / WAD),
                    uint128((oldEmas.index * alpha + spot * (WAD - alpha)) / WAD)
                );
                e.rates = [
                    uint24(spot * 1000 / Q96),
                    uint24(spot * 1000 / Q96),
                    uint24((uint256(e.emas.ammPrice) + e.emas.index) / 2 * 1000 / Q96)
                ];
                closeSr = TakerActionExpected.swap(
                    target, SIZE, WIDE_TICK_LOWER, WIDE_TICK_UPPER, 0, e.rates[0], e.rates[1], e.rates[2]
                );
                AdjustTakerParams memory closeParams = adjustTakerParams(id, 0, SIZE);
                closeParams.maxTotalFee = uint256(closeSr.totalFeeAmt);
                vm.prank(users.taker2);
                target.adjustTaker(closeParams);
                (,, uint256 middle,) = target.poolState();
                assertEq(middle, closeSr.ammPrice);
                assertNotEq(middle, spot, "the first leg moves the pool and live oracle");
                assertNotEq(middle * 1000 / Q96, uint256(e.rates[0]), "a fresh spot quote changes fees");
                uint256 middleEma =
                    ((uint256(oldEmas.ammPrice) + oldEmas.index) * alpha / 2 + middle * (WAD - alpha)) / WAD;
                assertNotEq(middleEma * 1000 / Q96, uint256(e.rates[2]), "recomputing EMAs changes fees");
            }
            SwapResult memory openSr = TakerActionExpected.swap(
                target, SIZE * 4 / 10, WIDE_TICK_LOWER, WIDE_TICK_UPPER, 0, e.rates[0], e.rates[1], e.rates[2]
            );
            assertNotEq(openSr.ammPrice, closeSr.ammPrice, "the second leg advances the pool again");
            int256 pnl = int256(SIZE * 4 / 10) * int256(spot) / int256(Q96) + openSr.delta.amount1();
            assertLt(pnl, 0);
            uint256 margin =
                uint256(SIZE * 4 / 10).fullMulDiv(spot, Q96).fullMulDivUp(TAKER_INIT_RATIO, E6) + uint256(-pnl);
            e.position = Position(
                toBalanceDelta(int128(SIZE * 4 / 10), openSr.delta.amount1()),
                uint128(margin),
                target.cumulatives().fundingX96
            );
            int256 fold = int256(e.oldPosition.delta.amount1()) + closeSr.delta.amount1();
            e.swap = _sumSwaps(closeSr, openSr);
            e.cash = int256(margin) - e.preview.settledMargin + e.swap.totalFeeAmt - fold;
        }
        vm.revertToState(snapshot);
        AdjustTakerParams memory p = adjustTakerParams(id, int128(e.cash), SIZE * 14 / 10);
        p.amt1Limit = uint256(-int256(e.swap.delta.amount1()));
        p.maxTotalFee = uint256(e.swap.totalFeeAmt) - 1;
        _expectAdjustRevert(target, users.taker2, p, Errors.MaxTotalFeeExceeded.selector);
        p.maxTotalFee++;
        p.amt1Limit--;
        _expectAdjustRevert(target, users.taker2, p, Errors.MaxAmtExceeded.selector);
        p.amt1Limit++;
        p.marginDelta--;
        _expectAdjustRevert(target, users.taker2, p, Errors.MarginRatioTooLow.selector);
        p.marginDelta++;
        vm.expectEmit(address(target));
        emit IPerp.TakerAdjusted(
            id,
            users.taker2,
            p.marginDelta,
            e.swap,
            e.preview.pendingFunding,
            e.preview.pendingUtil,
            e.position.delta,
            e.position.margin,
            e.position.lastCumlFundingX96
        );
        vm.prank(users.taker2);
        target.adjustTaker(p);
        assertEq(target.positions(id), e.position);
        assertEq(target.emas(), e.emas);
        assertEq(target.rates().lastMark, FixedPointMathLib.avg(e.swap.ammPrice, e.preview.markPrice));
        FeeFund memory expectedFees = FeeFund({
            insurance: (e.funds.insurance + e.swap.insuranceFeeAmt).toUint80(),
            creatorFees: (e.funds.creatorFees + e.swap.creatorFeeAmt).toUint80(),
            protocolFees: e.funds.protocolFees
        });
        assertEq(target.feeFund(), expectedFees);
        assertEq(int256(USDC.balanceOf(address(target))), int256(e.marketBalance) + e.cash);
        assertEq(int256(USDC.balanceOf(users.taker2)), int256(e.walletBalance) - e.cash);
        assertEq(
            int256(uint256(target.solvencyState().totalMargin)),
            int256(uint256(e.solvency.totalMargin)) + e.cash - int256(e.swap.feeFundFeeAmt)
        );
        _assertFlipCheckpoints(target, id, SIZE * 4 / 10);
    }

    /// @dev The issue's same-side case: an add filled below the mark still covers the existing leg's mark loss, in one
    /// call or when the withdrawal follows in a later call.
    function test_adjustTaker_Increase_ChargesExistingMarkLoss() public {
        uint256 posId = _dippedLong();
        int256 pnl = perp.previewPosition(posId).unrealizedPnl;
        assertLt(pnl, 0, "existing leg must be under water");
        // A fresh position of the combined size needs its own margin; the existing one brings margin less its loss.
        uint128 combinedMinMargin = 92e6;
        _assertMinOpenMargin(perp, users.taker1, 2 * SIZE, combinedMinMargin);
        int256 cash = int256(uint256(combinedMinMargin)) - int256(uint256(perp.positions(posId).margin)) - pnl;
        _assertMinMarginDelta(perp, users.taker1, posId, cash, SIZE); // one call

        vm.expectEmit(address(perp));
        emit IPerp.QuoteFolded(posId, pnl);
        _adjust(perp, users.taker1, posId, cash + 100e6, SIZE);
        _assertMinMarginDelta(perp, users.taker1, posId, -100e6, 0); // later withdrawal
    }

    /// @dev The mirror: an existing paper gain cannot absorb an add filled above the mark.
    function test_adjustTaker_Increase_ChargesFillLossAgainstPaperGain() public {
        uint256 posId = openTaker(takerParams(users.taker1, 80e6, SIZE, type(uint256).max));
        updateBeacon(INITIAL_INDEX * 106 / 100);
        _movePool(perp, INITIAL_INDEX * 1075 / 1000);
        PositionPreview memory pv = perp.previewPosition(posId);
        assertGt(pv.unrealizedPnl, 0, "existing leg must be in profit");
        // The add pays for itself as a fresh position would; the existing one only lends margin above its own need.
        int256 excess =
            int256(uint256(perp.positions(posId).margin)) - int256(pv.value.fullMulDivUp(TAKER_INIT_RATIO, E6));
        uint128 addMinMargin = 60_539_410;
        _assertMinOpenMargin(perp, users.taker1, SIZE, addMinMargin);
        int256 cash = int256(uint256(addMinMargin)) - excess;
        _assertMinMarginDelta(perp, users.taker1, posId, cash, SIZE);
    }

    function test_adjustTaker_Increase_FoldsFillLossAfterProfitableReduction() public {
        uint256 posId = openTaker(takerParams(users.taker1, 80e6, SIZE));
        updateBeacon(INITIAL_INDEX * 106 / 100);
        _movePool(perp, INITIAL_INDEX * 1075 / 1000);
        _adjust(perp, users.taker1, posId, 0, -SIZE * 99 / 100);

        Position memory before = perp.positions(posId);
        assertGt(before.delta.amount0(), 0, "long remains open");
        assertGt(before.delta.amount1(), 0, "partial reduction leaves positive quote");

        uint256 mark = perp.previewPosition(posId).markPrice;
        SwapResult memory fill = _swapExpected(perp, SIZE);
        int256 fillPnl = int256(fill.delta.amount0()) * int256(mark) / int256(Q96) + fill.delta.amount1();
        assertLt(fillPnl, 0, "increase fills above the mark");
        vm.expectEmit(address(perp));
        emit IPerp.QuoteFolded(posId, fillPnl);
        _adjust(perp, users.taker1, posId, 0, SIZE);

        Position memory after_ = perp.positions(posId);
        assertEq(after_.delta.amount0(), before.delta.amount0() + fill.delta.amount0());
        assertEq(after_.delta.amount1(), int256(before.delta.amount1()) + fill.delta.amount1() - fillPnl);
        assertEq(int256(uint256(after_.margin)), int256(uint256(before.margin)) + fillPnl);
    }

    /// @dev Nothing to hide, nothing folds: an add whose fill and existing leg both gain or both lose at the mark.
    function test_adjustTaker_NoFoldWithoutOffsettingLegs() public {
        uint256 posId = openTaker(takerParams(users.taker1, 200e6, SIZE, type(uint256).max));
        updateBeacon(INITIAL_INDEX * 106 / 100);
        _assertNoFold(users.taker1, posId, SIZE); // both gain: the leg is in profit and the pool lags below the mark
        updateBeacon(INITIAL_INDEX);
        _assertNoFold(users.taker1, posId, SIZE); // both lose: the leg and the add bought above the mark
    }

    // Helpers

    /// @dev Flips `posId` to `target` and compares it with closing, then opening `target` fresh with `deposit`, its
    /// least margin, from the same state: same cash, position, and funding base, with the closed position's realized
    /// PnL folded. Returns that fold.
    function _assertFlipIsCloseThenOpen(
        IPerpMock _perp,
        address holder,
        uint256 posId,
        int256 target,
        uint128 deposit
    )
        internal
        returns (int256 folded)
    {
        FlipExpected memory e;
        Position memory old = _perp.positions(posId);
        {
            PositionPreview memory pv = _perp.previewPosition(posId);
            e.funding = pv.pendingFunding;
            e.utilization = pv.pendingUtil;
        }
        uint256 snap = vm.snapshotState();
        // e.swap holds the close swap until the open swap is added to it
        e.swap = _swapExpected(_perp, -old.delta.amount0());
        int256 cash = int256(uint256(deposit)) - int256(_close(_perp, holder, posId));
        folded = old.delta.amount1() + e.swap.delta.amount1();
        _assertMinOpenMargin(_perp, holder, target, deposit);
        e.swap = _sumSwaps(e.swap, _swapExpected(_perp, target));
        e.position = _perp.positions(openTaker(_perp, takerParams(holder, deposit, target, type(uint256).max)));
        e.base = _perp.fundingState().baseX96;
        e.oi = _perp.openInterest();
        e.fees = _perp.feeFund();
        e.solvency = _perp.solvencyState();
        e.perpBalance = USDC.balanceOf(address(_perp));
        e.holderBalance = USDC.balanceOf(holder);
        vm.revertToState(snap);
        int256 perpDelta = target - old.delta.amount0();
        _assertMinMarginDelta(_perp, holder, posId, cash, perpDelta);
        uint256 nextBefore = _perp.nextPosId();
        vm.expectEmit(address(_perp));
        emit IPerp.QuoteFolded(posId, folded);
        vm.expectEmit(address(_perp));
        emit IPerp.TakerAdjusted(
            posId,
            holder,
            int128(cash),
            e.swap,
            e.funding,
            e.utilization,
            e.position.delta,
            e.position.margin,
            e.position.lastCumlFundingX96
        );
        _adjust(_perp, holder, posId, cash, perpDelta);
        assertEq(_perp.positions(posId), e.position);
        assertEq(_perp.fundingState().baseX96, e.base);
        assertEq(_perp.openInterest(), e.oi);
        assertEq(_perp.feeFund(), e.fees);
        assertEq(_perp.solvencyState(), e.solvency);
        assertEq(USDC.balanceOf(address(_perp)), e.perpBalance);
        assertEq(USDC.balanceOf(holder), e.holderBalance);
        assertEq(_perp.nextPosId(), nextBefore);
        assertEq(_perp.positionOwner(posId), holder);
        _assertFlipCheckpoints(_perp, posId, target);
    }

    function _swapExpected(IPerp _perp, int256 amount) internal view returns (SwapResult memory) {
        (,,, uint128 liquidity) = _perp.poolState();
        (uint24 creator, uint24 insurance, uint24 lp) =
            _perp.modules().fees.fees(liquidity, PricePair(0, 0), PricePair(0, 0));
        return TakerActionExpected.swap(_perp, amount, WIDE_TICK_LOWER, WIDE_TICK_UPPER, 0, creator, insurance, lp);
    }

    function _sumSwaps(SwapResult memory a, SwapResult memory b) internal pure returns (SwapResult memory) {
        b.delta = a.delta + b.delta;
        b.totalFeeAmt += a.totalFeeAmt;
        b.lpFeeAmt += a.lpFeeAmt;
        b.protocolFeeAmt += a.protocolFeeAmt;
        b.creatorFeeAmt += a.creatorFeeAmt;
        b.insuranceFeeAmt += a.insuranceFeeAmt;
        b.feeFundFeeAmt += a.feeFundFeeAmt;
        return b;
    }

    function _assertFlipCheckpoints(IPerp _perp, uint256 posId, int256 target) internal view {
        Cumulatives memory cumls = _perp.cumulatives();
        Taker memory expected = target > 0
            ? Taker(cumls.longUtilPaymentsX96, cumls.longReserveUtilPaymentsX96)
            : Taker(cumls.shortUtilPaymentsX96, cumls.shortReserveUtilPaymentsX96);
        assertEq(_perp.takerDetails(posId), expected, "new-side checkpoints");
        assertEq(_perp.positions(posId).lastCumlFundingX96, cumls.fundingX96);
        assertEq(_perp.makerDetails(posId).liquidity, 0);
        assertTakerSettled(_perp, posId);
    }

    /// @dev Adjusts `posId` by `perpDelta` on the default market and asserts it emits no QuoteFolded.
    function _assertNoFold(address holder, uint256 posId, int256 perpDelta) internal {
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.QuoteFolded(0, 0);
        _adjust(perp, holder, posId, 0, perpDelta);
    }

    /// @dev A long opened at the index; the index then drops 8% and sellers push the pool below the mark, so the leg
    /// is under water, the position liquidatable, and buying beats the mark.
    function _dippedLong() internal returns (uint256 posId) {
        posId = openTaker(takerParams(users.taker1, 55e6, SIZE, type(uint256).max));
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _movePool(perp, INITIAL_INDEX * 905 / 1000);
    }

    /// @dev One large trade moves the pool to `price`, as taker 1 when buying and taker 2 when selling; the single
    /// seeded range keeps liquidity constant.
    function _movePool(IPerp _perp, uint256 price) internal {
        (, uint160 sqrtPrice,, uint128 liquidity) = _perp.poolState();
        uint160 target = uint160(price.mulSqrt(Q96));
        int256 perps = int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, target, liquidity, false));
        if (target > sqrtPrice) {
            openTaker(_perp, takerParams(users.taker1, POOL_MOVER_MARGIN, perps, type(uint256).max));
        } else {
            openTaker(_perp, takerParams(users.taker2, POOL_MOVER_MARGIN, -perps, type(uint256).max));
        }
    }

    /// @dev `marginDelta`, negative for a withdrawal, is the least with which the adjustment passes: one unit less
    /// fails the margin check. Leaves state unchanged.
    function _assertMinMarginDelta(
        IPerp _perp,
        address holder,
        uint256 posId,
        int256 marginDelta,
        int256 perpDelta
    )
        internal
    {
        uint256 snap = vm.snapshotState();
        _expectAdjustRevert(
            _perp,
            holder,
            adjustTakerParams(posId, int128(marginDelta - 1), perpDelta),
            Errors.MarginRatioTooLow.selector
        );
        _adjust(_perp, holder, posId, marginDelta, perpDelta);
        vm.revertToState(snap);
    }

    /// @dev `margin` is the least a fresh position of `perpDelta` opens with: one unit less fails the margin check.
    /// Leaves state unchanged.
    function _assertMinOpenMargin(IPerp _perp, address holder, int256 perpDelta, uint128 margin) internal {
        uint256 snap = vm.snapshotState();
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(holder);
        _perp.openTaker(takerParams(holder, margin - 1, perpDelta, type(uint256).max));
        openTaker(_perp, takerParams(holder, margin, perpDelta, type(uint256).max));
        vm.revertToState(snap);
    }

    /// @dev A market with one wide maker 1 range, so liquidity is constant at every price these tests reach. It uses
    /// the suite's price-impact band, taker ratios of 10/7/4% and `_fees`.
    function _createWideRangePerp(IFees _fees) internal returns (IPerpMock newPerp) {
        Modules memory m = modules;
        m.priceImpact = impact;
        m.fees = _fees;
        m.marginRatios = new FlatMarginRatios(0, 0, 0, TAKER_INIT_RATIO, 0.07e6, 0.04e6);
        newPerp = createPerp(m);
        openMaker(
            newPerp, makerParams(users.maker1, WIDE_MAKER_MARGIN, WIDE_TICK_LOWER, WIDE_TICK_UPPER, WIDE_LIQUIDITY)
        );
    }

    function _adjust(IPerp _perp, address holder, uint256 posId, int256 marginDelta, int256 perpDelta) internal {
        vm.prank(holder);
        _perp.adjustTaker(adjustTakerParams(posId, int128(marginDelta), perpDelta));
    }

    /// @dev Closes `posId` and returns the USDC it paid out to `holder`.
    function _close(IPerp _perp, address holder, uint256 posId) internal returns (uint256 refund) {
        uint256 balance = USDC.balanceOf(holder);
        _adjust(_perp, holder, posId, 0, -_perp.positions(posId).delta.amount0());
        refund = USDC.balanceOf(holder) - balance;
    }

    /// @dev Expects adjusting with `p` as `holder` to revert with `selector`.
    function _expectAdjustRevert(IPerp _perp, address holder, AdjustTakerParams memory p, bytes4 selector) internal {
        vm.startPrank(holder);
        vm.expectRevert(selector);
        _perp.adjustTaker(p);
        vm.stopPrank();
    }
}
