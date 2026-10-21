// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";

import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";

/// @dev End-to-end coverage for the mark-anchored band and the convergence relaxation core applies to it. Both
/// default modules are deployed here because the rest of the suite runs against the mocks.
///
/// A beacon move relocates the band before any trade moves the amm, and core then relaxes the excluded side out to
/// the pre-swap price so the amm can travel toward the mark but never away. A deep maker is opened in setUp so
/// capacity is never the binding constraint: every revert asserted here is the band rejecting the trade.
contract PriceImpactConvergenceTest is Base {
    using FixedPointMathLib for uint256;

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

    Pricing internal pricingModule;
    PriceImpact internal priceImpactModule;

    function setUp() public override {
        super.setUp();

        pricingModule = new Pricing(users.owner, MAX_PREMIUM_RATIO);
        (perp, priceImpactModule) = _deployMarket();
    }

    // Reverts

    function test_openTaker_Reverts_AmmInsideBandMoveAboveTheBand() public {
        _expectRejected(BUY_ABOVE_BAND);
    }

    function test_openTaker_Reverts_AmmInsideBandMoveBelowTheBand() public {
        _expectRejected(SELL_BELOW_BAND);
    }

    function test_openTaker_Reverts_AmmBelowBandSellAwayFromTheMark() public {
        _moveIndex(INITIAL_INDEX * 3 / 2);

        _expectRejected(SELL_SMALL);
    }

    function test_openTaker_Reverts_AmmBelowBandCrossingOppositeBound() public {
        _strandAmm(false);

        _expectRejected(BUY_ABOVE_BAND);
    }

    function test_openTaker_Reverts_AmmAboveBandBuyAwayFromTheMark() public {
        _moveIndex(INITIAL_INDEX / 2);

        _expectRejected(BUY_SMALL);
    }

    function test_openTaker_Reverts_AmmAboveBandCrossingOppositeBound() public {
        _strandAmm(true);

        _expectRejected(SELL_ACROSS_LOWER_BOUND);
    }

    // Happy paths

    /// @dev The market opens with the pool exactly on the mark, so with a zero bound no swap that moves the price is
    /// admitted in either direction: the market is pinned until the mark itself moves.
    /// @dev Each market reads the module it was created with, so retuning one market's bound never reaches
    /// another market's band, in either direction.
    /// @dev Tightening the bound under an amm that already sits away from the mark must not strand it.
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

    /// @dev The band can leave a full liquidation unavailable without stranding the position. A counter-trade parks
    /// the amm back on the mark after the long opens; once the index drops and the bound is tightened to 1%, the
    /// full close would overshoot past the far bound, while a half-size close that stops short of it is admitted.
    /// 22 USDC clears the initial ratio at the $50 mark yet leaves the long liquidatable at $47 for the half-size
    /// close as well as the full one, since the eligibility gate subtracts the fee of the requested size.

    /// @dev No time is skipped, so the EMAs are still level, the premium clamp contributes nothing, and the mark
    /// lands exactly on the new index.
    /// @dev emaAmmPrice, the old anchor, is exactly what a trader could walk. Within one block the EMAs are frozen,
    /// so a swap moves the amm without moving its own band.
    function test_swap_AdmitsPriceExactlyAtLowerBound() public {
        (, uint160 sqrtBefore,, uint128 liquidity) = perp.poolState();
        uint256 size = 10_000;
        uint160 lower = SqrtPriceMath.getNextSqrtPriceFromAmount0RoundingUp(sqrtBefore, liquidity, size, true);
        vm.mockCall(
            address(priceImpactModule),
            abi.encodeWithSelector(IPriceImpact.sqrtPriceBounds.selector),
            abi.encode(uint256(lower), uint256(MAX_SQRT_PRICE_X96))
        );
        perp.touch();

        (, uint256 id) = _open(-int256(size));

        (, uint160 sqrtAfter,,) = perp.poolState();
        assertEq(sqrtAfter, lower, "protocol lower price bound is inclusive");
        assertEq(perp.positions(id).delta.amount0(), -int256(size));
    }

    function test_ammBelowBand_AllowsBuyTowardTheMark() public {
        _moveIndex(INITIAL_INDEX * 3 / 2);
        uint256 ammBefore = _ammPrice();

        _open(BUY_INSIDE_BAND);

        assertGt(_ammPrice(), ammBefore, "buy should have moved the amm toward the mark");
        assertLt(_ammPrice(), _lowerBound(), "this case is only meaningful while the amm is still below the band");
    }

    /// @dev One corrective swap does not have to restore the amm all the way: stopping inside the band, short of
    /// the mark, is enough.
    function test_ammAboveBand_AllowsSellTowardTheMark() public {
        _moveIndex(INITIAL_INDEX / 2);
        uint256 ammBefore = _ammPrice();

        _open(SELL_INSIDE_BAND);

        assertLt(_ammPrice(), ammBefore, "sell should have moved the amm toward the mark");
        assertGt(_ammPrice(), _upperBound(), "this case is only meaningful while the amm is still above the band");
    }

    // Helpers

    /// @dev Convergence is allowed to overshoot the mark, so long as it stops inside the far bound.
    /// @dev The distressed side is the corrective side: an index drop leaves the amm above the band, and closing a
    /// long sells into it; an index jump leaves the amm below the band, and closing a short buys into it. Partial
    /// liquidations take the same direction and pass the same band.
    /// @dev Tightens the band to 5% and moves the index so the $50 amm sits just outside it: $47 leaves it above the
    /// band, $53 below.
    function _strandAmm(bool above) internal {
        _setBound(0.05e18);
        _moveIndex(above ? INITIAL_INDEX * 47 / 50 : INITIAL_INDEX * 53 / 50);
        if (above) assertGt(_ammPrice(), _upperBound(), "the amm should start above the band");
        else assertLt(_ammPrice(), _lowerBound(), "the amm should start below the band");
    }

    /// @dev Out-of-band divergence can only shrink, and the opposite direction stays closed while it lasts.
    /// @dev The ratchet the old emaAmm anchor left open: pushing to the edge of the band and letting the EMA follow
    /// cannot carry the amm past index * (1 + m) * (1 + bound), or below index * (1 - m) * (1 - bound), because
    /// the mark is itself capped at (1 +/- m). The first `admitted` daily steps carry the amm past the mark's own
    /// limit, and the later ones are rejected, so the combined limit is reached rather than assumed.
    /// @dev Outside a collapsed band only the corrective direction stays open, and the far bound is the mark
    /// itself: the amm may approach the mark but not cross it, where a nonzero bound would have let it overshoot.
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
    /// @dev A market on the production pricing and price-impact modules with its own bound, plus the deep maker
    /// book described at the top.
    function _deployMarket() internal returns (Perp market, PriceImpact module) {
        module = new PriceImpact(users.owner, PRICE_IMPACT_BOUND);

        Modules memory bandModules = modules;
        bandModules.pricing = pricingModule;
        bandModules.priceImpact = module;

        market = createPerp(bandModules);

        openMaker(market, maker1Params());
        openMaker(market, maker2Params());

        openFundedMaker(market, 2000e6, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, 300000000);
    }

    /// @dev Each trade uses a fresh account, so sizing never has to account for an existing position. Funding
    /// happens here, ahead of the call under test, so a vm.expectRevert in the caller lands on openTaker itself.
    function _fund(Perp market, int256 perpDelta, uint128 margin)
        internal
        returns (address trader, OpenTakerParams memory params)
    {
        trader = fundNewHolder(market, margin);
        params = takerParams(trader, margin, perpDelta);
    }

    function _openWith(Perp market, int256 perpDelta, uint128 margin) internal returns (address trader, uint256 posId) {
        (posId, trader) = openFundedTaker(market, margin, perpDelta);
    }

    function _openOn(Perp market, int256 perpDelta) internal returns (address trader, uint256 posId) {
        return _openWith(market, perpDelta, DEEP_MARGIN);
    }

    function _open(int256 perpDelta) internal returns (address trader, uint256 posId) {
        return _openOn(perp, perpDelta);
    }

    function _expectRejectedOn(Perp market, int256 perpDelta) internal {
        (address trader, OpenTakerParams memory params) = _fund(market, perpDelta, DEEP_MARGIN);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        vm.prank(trader);
        market.openTaker(params);
    }

    function _expectRejected(int256 perpDelta) internal {
        _expectRejectedOn(perp, perpDelta);
    }

    function _close(address trader, uint256 posId, int256 perpDelta) internal {
        vm.prank(trader);
        perp.adjustTaker(adjustTakerParams(posId, 0, perpDelta, true, perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT));
    }

    function _expectCloseRejected(address trader, uint256 posId, int256 perpDelta) internal {
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        _close(trader, posId, perpDelta);
    }

    /// @dev Settles the new index into the cached rates, so the mark the helpers read matches the one swaps see.
    function _moveIndex(uint256 newIndex) internal {
        updateBeacon(newIndex);
        perp.touch();
    }

    function _setBound(PriceImpact module, uint256 newBound) internal {
        vm.prank(users.owner);
        module.setPriceImpactBound(newBound);
    }

    function _setBound(uint256 newBound) internal {
        _setBound(priceImpactModule, newBound);
    }

    function _setPremiumRatio(uint256 newRatio) internal {
        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(newRatio);
    }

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
}
