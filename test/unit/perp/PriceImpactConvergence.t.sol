// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {Pricing} from "../../../src/modules/Pricing.sol";
import {PriceImpact} from "../../../src/modules/PriceImpact.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @dev End-to-end coverage for the mark-anchored band and the convergence relaxation core applies to it. Both
/// default modules are deployed here because the rest of the suite runs against the mocks.
///
/// A beacon move relocates the band before any trade moves the amm, and core then relaxes the excluded side out to
/// the pre-swap price so the amm can travel toward the mark but never away. A deep maker is opened in setUp so
/// capacity is never the binding constraint: every revert asserted here is the band rejecting the trade.
contract PriceImpactConvergenceTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    uint256 internal constant MAX_PREMIUM_RATIO = 0.1e18;
    uint256 internal constant PRICE_IMPACT_BOUND = 0.1e18;

    /// @dev Measured against the setUp liquidity. From the $50 start: +1 lands at ~$51.02, +2 at ~$52.07, +3 at
    /// ~$54.10, +4 at ~$56.31, -1 at ~$49.01, -2 at ~$48.05, -3 at ~$46.40, -4 at ~$44.74 and -5 at ~$43.17.
    int256 internal constant BUY_SMALL = 1e6;
    int256 internal constant BUY_INSIDE_BAND = 2e6;
    int256 internal constant BUY_ACROSS_MARK = 3e6;
    int256 internal constant BUY_ABOVE_BAND = 4e6;
    int256 internal constant SELL_SMALL = -1e6;
    int256 internal constant SELL_INSIDE_BAND = -2e6;
    int256 internal constant SELL_ACROSS_MARK = -3e6;
    int256 internal constant SELL_BELOW_BAND = -4e6;
    int256 internal constant SELL_ACROSS_LOWER_BOUND = -5e6;

    /// @dev Keeps every trade in the ladder above well clear of the initial ratio, so the band is the only gate.
    uint128 internal constant DEEP_MARGIN = 500e6;
    /// @dev Just enough margin to clear the initial ratio, so a later index move makes the position liquidatable.
    uint128 internal constant THIN_MARGIN = 8e6;

    address internal moduleOwner = makeAddr("MODULE_OWNER");
    address internal bigMaker = makeAddr("BIG_MAKER");

    Pricing internal pricingModule;
    PriceImpact internal priceImpactModule;
    Perp internal perp;
    uint256 internal traderNonce;

    function setUp() public override {
        super.setUp();

        pricingModule = new Pricing(moduleOwner, MAX_PREMIUM_RATIO);
        (perp, priceImpactModule) = _deployMarket(PERP_SALT);
    }

    /* THE BAND FOLLOWS THE MARK, NOT THE AMM */

    /// @dev No time is skipped, so the EMAs are still level, the premium clamp contributes nothing, and the mark
    /// lands exactly on the new index.
    function test_bandRelocatesWithTheMarkNotTheAmm() public {
        uint256 ammBefore = _ammPrice();

        _moveIndex(INITIAL_INDEX * 3 / 2);

        assertEq(_ammPrice(), ammBefore, "beacon move must not touch the amm");
        assertEq(perp.rates().lastMark, INITIAL_INDEX * 3 / 2, "mark should track the index at full weight");
    }

    /// @dev emaAmmPrice, the old anchor, is exactly what a trader could walk. Within one block the EMAs are frozen,
    /// so a swap moves the amm without moving its own band.
    function test_swapDoesNotMoveTheMarkInTheSameBlock() public {
        uint256 markBefore = perp.rates().lastMark;
        uint256 ammBefore = _ammPrice();

        _open(BUY_INSIDE_BAND);

        assertGt(_ammPrice(), ammBefore, "the swap should have moved the amm");
        assertEq(perp.rates().lastMark, markBefore, "a swap must not move the mark in the same block");
    }

    /// @dev Each market reads the module it was created with, so retuning one market's bound never reaches
    /// another market's band, in either direction.
    function test_separateModulesHaveIndependentBounds() public {
        (Perp other, PriceImpact otherModule) = _deployMarket(bytes32("other"));

        _setBound(otherModule, 0.5e18);
        _expectRejected(BUY_ABOVE_BAND);
        _openOn(other, BUY_ABOVE_BAND);

        _setBound(0);
        _expectRejected(SELL_SMALL);
        _openOn(other, SELL_SMALL);
    }

    /* AMM INSIDE THE BAND: STRICTLY BOUNDED IN BOTH DIRECTIONS */

    function test_ammInsideBand_AllowsMovesWithinTheBand() public {
        uint256 start = _ammPrice();

        _open(BUY_INSIDE_BAND);
        uint256 afterBuy = _ammPrice();
        assertGt(afterBuy, start, "the buy should have moved the amm up");

        _open(SELL_INSIDE_BAND);
        assertLt(_ammPrice(), afterBuy, "the sell should have moved the amm back down");
    }

    /// @dev The bound check runs after the pool swap, so the revert is what unwinds it.
    function test_ammInsideBand_RejectsMoveAboveTheBand() public {
        uint256 ammBefore = _ammPrice();

        _expectRejected(BUY_ABOVE_BAND);

        assertEq(_ammPrice(), ammBefore, "a rejected swap must leave the pool untouched");
    }

    function test_ammInsideBand_RejectsMoveBelowTheBand() public {
        _expectRejected(SELL_BELOW_BAND);
    }

    /// @dev The revert unwinds the pool swap together with everything booked around it: fees, open interest, the
    /// physical ledger, rates, cumulatives, position records and the USDC that moved. Both entry points that swap
    /// are exercised, a fresh open and a close of an existing position.
    function test_rejectedSwapLeavesAccountingUntouched() public {
        (address trader, uint256 posId) = _open(BUY_SMALL);
        _moveIndex(INITIAL_INDEX * 3 / 2);
        bytes32 before = _accountingDigest(posId);

        _expectRejected(SELL_SMALL);
        _expectCloseRejected(trader, posId, -BUY_SMALL);

        assertEq(_accountingDigest(posId), before, "a rejected swap must leave every accounting bucket untouched");
    }

    /* AMM BELOW THE BAND: ONLY UPWARD MOVES ALLOWED */

    function test_ammBelowBand_AllowsBuyTowardTheMark() public {
        _moveIndex(INITIAL_INDEX * 3 / 2);
        uint256 ammBefore = _ammPrice();

        _open(BUY_INSIDE_BAND);

        assertGt(_ammPrice(), ammBefore, "buy should have moved the amm toward the mark");
        assertLt(_ammPrice(), _lowerBound(), "this case is only meaningful while the amm is still below the band");
    }

    function test_ammBelowBand_RejectsSellAwayFromTheMark() public {
        _moveIndex(INITIAL_INDEX * 3 / 2);

        _expectRejected(SELL_SMALL);
    }

    /// @dev One corrective swap does not have to restore the amm all the way: stopping inside the band, short of
    /// the mark, is enough.
    function test_ammBelowBand_CorrectiveSwapMayReenterTheBandShortOfTheMark() public {
        _strandAmm(false);

        _open(BUY_INSIDE_BAND);

        _assertInsideBand();
        assertLt(_ammPrice(), _mark(), "the corrective swap should have stopped short of the mark");
    }

    function test_ammBelowBand_CorrectiveSwapMayCrossTheMark() public {
        _strandAmm(false);

        _open(BUY_ACROSS_MARK);

        _assertInsideBand();
        assertGt(_ammPrice(), _mark(), "the corrective swap should have crossed the mark");
    }

    function test_ammBelowBand_CorrectiveSwapCannotCrossTheOppositeBound() public {
        _strandAmm(false);

        _expectRejected(BUY_ABOVE_BAND);
    }

    /* AMM ABOVE THE BAND: ONLY DOWNWARD MOVES ALLOWED */

    function test_ammAboveBand_AllowsSellTowardTheMark() public {
        _moveIndex(INITIAL_INDEX / 2);
        uint256 ammBefore = _ammPrice();

        _open(SELL_INSIDE_BAND);

        assertLt(_ammPrice(), ammBefore, "sell should have moved the amm toward the mark");
        assertGt(_ammPrice(), _upperBound(), "this case is only meaningful while the amm is still above the band");
    }

    function test_ammAboveBand_RejectsBuyAwayFromTheMark() public {
        _moveIndex(INITIAL_INDEX / 2);

        _expectRejected(BUY_SMALL);
    }

    function test_ammAboveBand_CorrectiveSwapMayReenterTheBandShortOfTheMark() public {
        _strandAmm(true);

        _open(SELL_INSIDE_BAND);

        _assertInsideBand();
        assertGt(_ammPrice(), _mark(), "the corrective swap should have stopped short of the mark");
    }

    /// @dev Convergence is allowed to overshoot the mark, so long as it stops inside the far bound.
    function test_ammAboveBand_CorrectiveSwapMayCrossTheMark() public {
        _strandAmm(true);

        _open(SELL_ACROSS_MARK);

        _assertInsideBand();
        assertLt(_ammPrice(), _mark(), "the corrective swap should have crossed the mark");
    }

    function test_ammAboveBand_CorrectiveSwapCannotCrossTheOppositeBound() public {
        _strandAmm(true);

        _expectRejected(SELL_ACROSS_LOWER_BOUND);
    }

    /* ZERO BOUND: THE BAND COLLAPSES ONTO THE MARK */

    /// @dev The market opens with the pool exactly on the mark, so with a zero bound no swap that moves the price is
    /// admitted in either direction: the market is pinned until the mark itself moves.
    function test_zeroBound_AmmOnTheMark_RejectsEverySwap() public {
        _setBound(0);
        (, uint160 sqrtPriceBefore,,) = perp.poolState();
        assertEq(sqrtPriceBefore, _mark().mulSqrt(Q96), "the pool should start exactly on the mark");

        _expectRejected(BUY_SMALL);
        _expectRejected(SELL_SMALL);

        (, uint160 sqrtPriceAfter,,) = perp.poolState();
        assertEq(sqrtPriceAfter, sqrtPriceBefore, "rejected swaps must leave the pool on the mark");
    }

    function test_zeroBound_AmmAboveTheMark_AdmitsOnlyConvergenceShortOfTheMark() public {
        _assertZeroBoundAdmitsOnlyConvergenceShortOfTheMark(true);
    }

    function test_zeroBound_AmmBelowTheMark_AdmitsOnlyConvergenceShortOfTheMark() public {
        _assertZeroBoundAdmitsOnlyConvergenceShortOfTheMark(false);
    }

    /* BOUND CHANGES AND REPEATED SWAPS */

    /// @dev Tightening the bound under an amm that already sits away from the mark must not strand it.
    function test_tighteningTheBoundStillAllowsConvergence() public {
        _moveIndex(INITIAL_INDEX * 11 / 10);
        _setBound(0.01e18);
        assertLt(_ammPrice(), _lowerBound(), "the tightened band should now exclude the amm");

        uint256 ammBefore = _ammPrice();
        _open(BUY_SMALL);
        assertGt(_ammPrice(), ammBefore, "convergence must survive a tightened bound");

        _expectRejected(SELL_SMALL);
    }

    function test_repeatedSwapsCannotWorsenDivergence_AboveBand() public {
        _assertRepeatedSwapsOnlyConverge(INITIAL_INDEX / 2, SELL_SMALL, BUY_SMALL);
    }

    function test_repeatedSwapsCannotWorsenDivergence_BelowBand() public {
        _assertRepeatedSwapsOnlyConverge(INITIAL_INDEX * 3 / 2, BUY_SMALL, SELL_SMALL);
    }

    function test_ammCannotRatchetAboveTheCombinedBound() public {
        _assertAmmCannotRatchetPastTheCombinedBound(0.5e6);
    }

    function test_ammCannotRatchetBelowTheCombinedBound() public {
        _assertAmmCannotRatchetPastTheCombinedBound(-0.5e6);
    }

    /* CLOSES THE ASYMMETRY LEAVES UNAVAILABLE */

    /// @dev The convergence rule is one-directional, and that has a cost: while the amm sits below the band every
    /// sell moves away from the mark, so a long cannot close or even reduce, however profitable it is at the new
    /// mark, until the amm converges or the mark comes back. The short opened alongside it buys toward the mark and
    /// closes freely.
    function test_closeUnavailable_LongCannotSellWhileTheAmmSitsBelowTheBand() public {
        _assertCloseUnavailableWhileStranded(BUY_SMALL, INITIAL_INDEX * 3 / 2);
    }

    /// @dev The mirror: above the band every buy moves away from the mark, so a short cannot close while a long can.
    function test_closeUnavailable_ShortCannotBuyWhileTheAmmSitsAboveTheBand() public {
        _assertCloseUnavailableWhileStranded(SELL_SMALL, INITIAL_INDEX / 2);
    }

    /* LIQUIDATION IN THE CORRECTIVE DIRECTION */

    /// @dev The distressed side is the corrective side: an index drop leaves the amm above the band, and closing a
    /// long sells into it; an index jump leaves the amm below the band, and closing a short buys into it. Partial
    /// liquidations take the same direction and pass the same band.
    function test_liquidatingALongSellsTowardTheMark() public {
        _assertForcedCloseConverges(BUY_SMALL, false);
    }

    function test_liquidatingAShortBuysTowardTheMark() public {
        _assertForcedCloseConverges(SELL_SMALL, false);
    }

    function test_partiallyLiquidatingALongSellsTowardTheMark() public {
        _assertForcedCloseConverges(BUY_SMALL, true);
    }

    function test_partiallyLiquidatingAShortBuysTowardTheMark() public {
        _assertForcedCloseConverges(SELL_SMALL, true);
    }

    /// @dev The band can leave a full liquidation unavailable without stranding the position. A counter-trade parks
    /// the amm back on the mark after the long opens; once the index drops and the bound is tightened to 1%, the
    /// full close would overshoot past the far bound, while a half-size close that stops short of it is admitted.
    /// 22 USDC clears the initial ratio at the $50 mark yet leaves the long liquidatable at $47 for the half-size
    /// close as well as the full one, since the eligibility gate subtracts the fee of the requested size.
    function test_partialLiquidation_AdmittedWhenTheFullCloseWouldCrossTheOppositeBound() public {
        (, uint256 posId) = _openWith(perp, BUY_ACROSS_MARK, 22e6);
        _open(-BUY_ACROSS_MARK);
        _moveIndex(INITIAL_INDEX * 47 / 50);
        _setBound(0.01e18);
        _assertOutsideBand();
        assertTrue(perp.previewPosition(posId).liquidatable, "the long should be liquidatable");

        uint128 full = _fullTakerAmount(posId);
        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, full);

        uint256 divergenceBefore = _divergence();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, full / 2);

        assertEq(_fullTakerAmount(posId), full - full / 2, "half the exposure should remain");
        assertLt(_divergence(), divergenceBefore, "the partial close should have moved the amm toward the mark");
        _assertOutsideBand();
    }

    /* SCENARIOS */

    /// @dev Tightens the band to 5% and moves the index so the $50 amm sits just outside it: $47 leaves it above the
    /// band, $53 below.
    function _strandAmm(bool above) internal {
        _setBound(0.05e18);
        _moveIndex(above ? INITIAL_INDEX * 47 / 50 : INITIAL_INDEX * 53 / 50);
        if (above) assertGt(_ammPrice(), _upperBound(), "the amm should start above the band");
        else assertLt(_ammPrice(), _lowerBound(), "the amm should start below the band");
    }

    /// @dev Out-of-band divergence can only shrink, and the opposite direction stays closed while it lasts.
    function _assertRepeatedSwapsOnlyConverge(uint256 strandedIndex, int256 corrective, int256 divergent) internal {
        _moveIndex(strandedIndex);

        for (uint256 i; i < 3; ++i) {
            uint256 divergenceBefore = _divergence();

            _expectRejected(divergent);

            _open(corrective);
            assertLt(_divergence(), divergenceBefore, "each accepted swap must reduce the divergence");
            _assertOutsideBand();
        }
    }

    /// @dev The ratchet the old emaAmm anchor left open: pushing to the edge of the band and letting the EMA follow
    /// cannot carry the amm past index * (1 + m) * (1 + bound), or below index * (1 - m) * (1 - bound), because
    /// the mark is itself capped at (1 +/- m). The early steps are admitted and carry the amm past the mark's own
    /// limit, so the combined limit is reached rather than assumed.
    function _assertAmmCannotRatchetPastTheCombinedBound(int256 step) internal {
        _setPremiumRatio(0.02e18);
        _setBound(0.02e18);

        bool up = step > 0;
        uint256 markLimit = INITIAL_INDEX.mulWad(up ? 1.02e18 : 0.98e18);
        uint256 ammLimit = markLimit.mulWad(up ? 1.02e18 : 0.98e18);
        uint256 accepted;

        for (uint256 i; i < 5; ++i) {
            if (_tryOpen(step)) ++accepted;
            skip(1 days);
            perp.touch();

            if (up) {
                assertLe(_mark(), markLimit, "mark exceeded the index premium bound");
                assertLe(_ammPrice(), ammLimit, "amm exceeded index * (1 + m) * (1 + delta)");
            } else {
                assertGe(_mark(), markLimit, "mark fell below the index discount bound");
                assertGe(_ammPrice(), ammLimit, "amm fell below index * (1 - m) * (1 - delta)");
            }
        }

        assertGt(accepted, 0, "the case only bites if swaps were admitted");
        if (up) assertGt(_ammPrice(), markLimit, "the buys should have carried the amm past the mark's own cap");
        else assertLt(_ammPrice(), markLimit, "the sells should have carried the amm below the mark's own floor");
    }

    /// @dev Outside a collapsed band only the corrective direction stays open, and the far bound is the mark
    /// itself: the amm may approach the mark but not cross it, where a nonzero bound would have let it overshoot.
    function _assertZeroBoundAdmitsOnlyConvergenceShortOfTheMark(bool above) internal {
        _strandAmm(above);
        _setBound(0);
        uint256 divergenceBefore = _divergence();

        _expectRejected(above ? BUY_SMALL : SELL_SMALL);
        _expectRejected(above ? SELL_ACROSS_MARK : BUY_ACROSS_MARK);
        _open(above ? SELL_SMALL : BUY_SMALL);

        assertLt(_divergence(), divergenceBefore, "the corrective swap should have moved the amm toward the mark");
        if (above) assertGt(_ammPrice(), _mark(), "the amm must stop short of the mark");
        else assertLt(_ammPrice(), _mark(), "the amm must stop short of the mark");
    }

    /// @dev Opens a position and its opposite, strands the amm on the side where the first one's close moves away
    /// from the mark, and checks that it can neither close nor reduce while the opposite side closes freely, until
    /// the index returns and the band re-centres.
    function _assertCloseUnavailableWhileStranded(int256 blockedDelta, uint256 strandedIndex) internal {
        (address blockedTrader, uint256 blockedId) = _open(blockedDelta);
        (address freeTrader, uint256 freeId) = _open(-blockedDelta);
        _moveIndex(strandedIndex);
        _assertOutsideBand();
        assertGt(perp.previewPosition(blockedId).unrealizedPnl, 0, "the blocked side is in profit at the new mark");

        _expectCloseRejected(blockedTrader, blockedId, -blockedDelta);
        _expectCloseRejected(blockedTrader, blockedId, -blockedDelta / 2);

        _close(freeTrader, freeId, blockedDelta);
        assertEq(perp.positionOwner(freeId), address(0), "the opposite side should have closed toward the mark");
        assertEq(position(perp, blockedId).delta.amount0(), blockedDelta, "the blocked side still carries exposure");

        _moveIndex(INITIAL_INDEX);
        _close(blockedTrader, blockedId, -blockedDelta);
        assertEq(perp.positionOwner(blockedId), address(0), "the close should go through once the band re-centres");
    }

    /// @dev Opens a thin position, moves the index against it until it is liquidatable with the amm on the far side
    /// of the band, then liquidates all or half of it and checks the forced close moved the amm toward the mark.
    function _assertForcedCloseConverges(int256 perpDelta, bool half) internal {
        (address holder, uint256 posId) = _openWith(perp, perpDelta, THIN_MARGIN);
        _moveIndex(perpDelta > 0 ? INITIAL_INDEX * 4 / 5 : INITIAL_INDEX * 6 / 5);
        _assertOutsideBand();
        assertTrue(perp.previewPosition(posId).liquidatable, "the position should be liquidatable");

        uint128 full = _fullTakerAmount(posId);
        uint128 amount = half ? full / 2 : full;
        uint256 divergenceBefore = _divergence();

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, amount);

        assertLt(_divergence(), divergenceBefore, "the forced close should have moved the amm toward the mark");
        assertEq(_fullTakerAmount(posId), full - amount, "the liquidation should close exactly the requested amount");
        assertEq(perp.positionOwner(posId), half ? holder : address(0), "ownership should follow the remaining size");
        if (half) _assertOutsideBand();
    }

    /* MARKET AND TRADE HELPERS */

    /// @dev A market on the production pricing and price-impact modules with its own bound, plus the deep maker
    /// book described at the top.
    function _deployMarket(bytes32 salt) internal returns (Perp market, PriceImpact module) {
        module = new PriceImpact(moduleOwner, PRICE_IMPACT_BOUND);

        Modules memory bandModules = modules;
        bandModules.pricing = pricingModule;
        bandModules.priceImpact = module;

        market = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), bandModules, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );

        _openMaker(market, MAKER_1_OPENER, maker1Params);
        _openMaker(market, MAKER_2_OPENER, maker2Params);

        OpenMakerParams memory deepMaker = maker2Params;
        deepMaker.holder = bigMaker;
        deepMaker.liquidity = 300000000;
        deepMaker.margin = 2000e6;
        _openMaker(market, bigMaker, deepMaker);
    }

    function _openMaker(Perp market, address opener, OpenMakerParams memory params) internal {
        deal(USDC, opener, params.margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(market), params.margin);
        market.openMaker(params);
        vm.stopPrank();
    }

    /// @dev Each trade uses a fresh account, so sizing never has to account for an existing position. Funding
    /// happens here, ahead of the call under test, so a vm.expectRevert in the caller lands on openTaker itself.
    function _fund(Perp market, int256 perpDelta, uint128 margin)
        internal
        returns (address trader, OpenTakerParams memory params)
    {
        trader = address(uint160(uint256(keccak256(abi.encode("TRADER", traderNonce++)))));

        deal(USDC, trader, margin);
        vm.prank(trader);
        USDC.safeApprove(address(market), margin);

        params = OpenTakerParams({
            holder: trader,
            margin: margin,
            perpDelta: perpDelta,
            amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });
    }

    function _openWith(Perp market, int256 perpDelta, uint128 margin) internal returns (address trader, uint256 posId) {
        OpenTakerParams memory params;
        (trader, params) = _fund(market, perpDelta, margin);
        vm.prank(trader);
        posId = market.openTaker(params);
    }

    function _openOn(Perp market, int256 perpDelta) internal returns (address trader, uint256 posId) {
        return _openWith(market, perpDelta, DEEP_MARGIN);
    }

    /// @dev Public so _tryOpen can reach it through an external call.
    function _open(int256 perpDelta) public returns (address trader, uint256 posId) {
        return _openOn(perp, perpDelta);
    }

    function _tryOpen(int256 perpDelta) internal returns (bool opened) {
        try this._open(perpDelta) {
            return true;
        } catch {
            return false;
        }
    }

    function _expectRejectedOn(Perp market, int256 perpDelta) internal {
        (address trader, OpenTakerParams memory params) = _fund(market, perpDelta, DEEP_MARGIN);
        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(trader);
        market.openTaker(params);
    }

    function _expectRejected(int256 perpDelta) internal {
        _expectRejectedOn(perp, perpDelta);
    }

    function _close(address trader, uint256 posId, int256 perpDelta) internal {
        vm.prank(trader);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                reduceOnly: true,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function _expectCloseRejected(address trader, uint256 posId, int256 perpDelta) internal {
        vm.expectRevert(PriceImpactTooHigh.selector);
        _close(trader, posId, perpDelta);
    }

    function _fullTakerAmount(uint256 posId) internal view returns (uint128) {
        int128 amount0 = position(perp, posId).delta.amount0();
        return uint128(amount0 < 0 ? -amount0 : amount0);
    }

    /* CONFIGURATION HELPERS */

    /// @dev Settles the new index into the cached rates, so the mark the helpers read matches the one swaps see.
    function _moveIndex(uint256 newIndex) internal {
        updateBeacon(newIndex);
        perp.touch();
    }

    function _setBound(PriceImpact module, uint256 newBound) internal {
        vm.prank(moduleOwner);
        module.setPriceImpactBound(newBound);
    }

    function _setBound(uint256 newBound) internal {
        _setBound(priceImpactModule, newBound);
    }

    function _setPremiumRatio(uint256 newRatio) internal {
        vm.prank(moduleOwner);
        pricingModule.setMaxPremiumRatio(newRatio);
    }

    /* STATE READERS */

    function _ammPrice() internal view returns (uint256 ammPrice) {
        (,, ammPrice,) = perp.poolState();
    }

    function _mark() internal view returns (uint256) {
        return perp.rates().lastMark;
    }

    function _lowerBound() internal view returns (uint256) {
        return _mark().mulWad(WAD - priceImpactModule.priceImpactBound());
    }

    function _upperBound() internal view returns (uint256) {
        return _mark().mulWad(WAD + priceImpactModule.priceImpactBound());
    }

    /// @dev Distance between the amm and the mark, whichever side the amm is on.
    function _divergence() internal view returns (uint256) {
        (uint256 amm, uint256 mark) = (_ammPrice(), _mark());
        return amm > mark ? amm - mark : mark - amm;
    }

    function _assertInsideBand() internal view {
        assertGe(_ammPrice(), _lowerBound(), "the amm should be inside the band");
        assertLe(_ammPrice(), _upperBound(), "the amm should be inside the band");
    }

    function _assertOutsideBand() internal view {
        uint256 amm = _ammPrice();
        assertTrue(amm > _upperBound() || amm < _lowerBound(), "the amm should be outside the band");
    }

    /// @dev Everything a swap can touch, hashed so a rejected trade can be checked against the whole of it at once.
    function _accountingDigest(uint256 posId) internal view returns (bytes32) {
        (int24 tick, uint160 sqrtPrice, uint256 ammPrice, uint128 liquidity) = perp.poolState();
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        return keccak256(
            abi.encode(
                tick,
                sqrtPrice,
                ammPrice,
                liquidity,
                longClose,
                shortClose,
                perp.solvencyState(),
                perp.feeFund(),
                perp.openInterest(),
                perp.capacity(),
                perp.rates(),
                perp.cumulatives(),
                perp.nextPosId(),
                perp.positions(posId),
                perp.takerDetails(posId),
                perp.positionOwner(posId),
                USDC.balanceOf(address(perp))
            )
        );
    }
}
