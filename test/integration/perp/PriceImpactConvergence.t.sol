// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {MAX_SQRT_PRICE_X96, Q96, WAD} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {OpenTakerParams} from "src/libraries/Structs.sol";

import {Base} from "../../Base.sol";

/// @dev End-to-end coverage for the mark-anchored band and the convergence relaxation core applies to it, on the
/// default market, whose pricing and price-impact modules are the production contracts.
///
/// A beacon move relocates the band before any trade moves the amm, and core then relaxes the excluded side out to
/// the pre-swap price so the amm can travel toward the mark but never away. A deep maker is opened in setUp so
/// capacity is never the binding constraint: every revert asserted here is the band rejecting the trade.
contract PriceImpactConvergenceTest is Base {
    using FixedPointMathLib for uint256;

    /// @dev Measured against the setUp liquidity. From the $50 start: +1 lands at ~$51.02, +2 at ~$52.07, +4 at
    /// ~$56.31, -1 at ~$49.01, -2 at ~$48.05, -4 at ~$44.74 and -5 at ~$43.17.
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

    // the deep maker (DEEP_MAKER_LIQUIDITY over maker 2's range) holds more margin here, so the band moves never
    // make it liquidatable
    uint128 internal constant DEEP_BOOK_MARGIN = 2000e6;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openMaker(
            makerParams(users.maker2, DEEP_BOOK_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, DEEP_MAKER_LIQUIDITY)
        );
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

    function test_correctiveSwap_ReentersBandAndMayCrossMark() public {
        for (uint256 i; i < 4; ++i) {
            uint256 state = vm.snapshotState();
            bool above = i >= 2;
            bool crossMark = i % 2 != 0;
            _strandAmm(above);
            int256 size = above
                ? (crossMark ? SELL_ACROSS_MARK : SELL_INSIDE_BAND)
                : (crossMark ? BUY_ACROSS_MARK : BUY_INSIDE_BAND);

            (, uint256 id) = _open(size);

            assertGe(_ammPrice(), _lowerBound(), "the amm should be inside the band");
            assertLe(_ammPrice(), _upperBound(), "the amm should be inside the band");
            assertEq(perp.positions(id).delta.amount0(), size);
            assertNotEq(_ammPrice(), _mark());
            assertEq(_ammPrice() > _mark(), above != crossMark, "corrective swap ends on the expected side");
            assertTrue(vm.revertToStateAndDelete(state));
        }
    }

    function test_zeroBound_OnMarkRejectsBothDirections() public {
        _setBound(0);
        (, uint160 sqrtBefore,,) = perp.poolState();
        assertEq(sqrtBefore, _mark().mulSqrt(Q96));
        _expectRejected(BUY_SMALL);
        _expectRejected(SELL_SMALL);
        (, uint160 sqrtAfter,,) = perp.poolState();
        assertEq(sqrtAfter, sqrtBefore);
    }

    function test_zeroBound_OutsideMarkAdmitsOnlyConvergenceShortOfMark() public {
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            bool above = i == 0;
            _strandAmm(above);
            _setBound(0);
            uint256 divergenceBefore = _divergence();
            _expectRejected(above ? BUY_SMALL : SELL_SMALL);
            _expectRejected(above ? SELL_ACROSS_MARK : BUY_ACROSS_MARK);

            int256 size = above ? SELL_SMALL : BUY_SMALL;
            (, uint256 id) = _open(size);

            assertEq(perp.positions(id).delta.amount0(), size);
            assertLt(_divergence(), divergenceBefore);
            assertNotEq(_ammPrice(), _mark());
            assertEq(_ammPrice() > _mark(), above, "corrective swap must stop short of mark");
            assertTrue(vm.revertToStateAndDelete(state));
        }
    }

    /// @dev The convergence rule is one-directional, and that has a cost: while the amm sits below the band every
    /// sell moves away from the mark, so a long cannot close or even reduce, however profitable it is at the new
    /// mark, until the amm converges or the mark comes back. The short opened alongside it buys toward the mark and
    /// closes freely.
    function test_adjustTaker_LongCannotSellWhileTheAmmSitsBelowTheBand() public {
        _assertCloseUnavailableWhileStranded(BUY_SMALL, INITIAL_INDEX * 3 / 2);
    }

    /// @dev The mirror: above the band every buy moves away from the mark, so a short cannot close while a long can.
    function test_adjustTaker_ShortCannotBuyWhileTheAmmSitsAboveTheBand() public {
        _assertCloseUnavailableWhileStranded(SELL_SMALL, INITIAL_INDEX / 2);
    }

    function test_openTaker_AdmitsPriceExactlyAtLowerBound() public {
        (, uint160 sqrtBefore,, uint128 liquidity) = perp.poolState();
        uint256 size = 10_000;
        uint160 lower = SqrtPriceMath.getNextSqrtPriceFromAmount0RoundingUp(sqrtBefore, liquidity, size, true);
        vm.mockCall(
            address(priceImpact),
            abi.encodeWithSelector(IPriceImpact.sqrtPriceBounds.selector),
            abi.encode(uint256(lower), uint256(MAX_SQRT_PRICE_X96))
        );
        perp.touch();

        (, uint256 id) = _open(-int256(size));

        (, uint160 sqrtAfter,,) = perp.poolState();
        assertEq(sqrtAfter, lower, "protocol lower price bound is inclusive");
        assertEq(perp.positions(id).delta.amount0(), -int256(size));
    }

    function test_openTaker_AmmBelowBandAllowsBuyTowardTheMark() public {
        _moveIndex(INITIAL_INDEX * 3 / 2);
        uint256 ammBefore = _ammPrice();

        _open(BUY_INSIDE_BAND);

        assertGt(_ammPrice(), ammBefore, "buy should have moved the amm toward the mark");
        assertLt(_ammPrice(), _lowerBound(), "this case is only meaningful while the amm is still below the band");
    }

    /// @dev One corrective swap does not have to restore the amm all the way: stopping inside the band, short of
    /// the mark, is enough.
    function test_openTaker_AmmAboveBandAllowsSellTowardTheMark() public {
        _moveIndex(INITIAL_INDEX / 2);
        uint256 ammBefore = _ammPrice();

        _open(SELL_INSIDE_BAND);

        assertLt(_ammPrice(), ammBefore, "sell should have moved the amm toward the mark");
        assertGt(_ammPrice(), _upperBound(), "this case is only meaningful while the amm is still above the band");
    }

    // Helpers

    /// @dev Tightens the band to 5% and moves the index so the $50 amm sits just outside it: $47 leaves it above the
    /// band, $53 below.
    function _strandAmm(bool above) internal {
        _setBound(0.05e18);
        _moveIndex(above ? INITIAL_INDEX * 47 / 50 : INITIAL_INDEX * 53 / 50);
        if (above) assertGt(_ammPrice(), _upperBound(), "the amm should start above the band");
        else assertLt(_ammPrice(), _lowerBound(), "the amm should start below the band");
    }

    /// @dev Opens a position and its opposite, strands the amm on the side where the first one's close moves away
    /// from the mark, and checks that it can neither close nor reduce while the opposite side closes freely, until
    /// the index returns and the band re-centres.
    function _assertCloseUnavailableWhileStranded(int256 blockedDelta, uint256 strandedIndex) internal {
        (address blockedHolder, uint256 blockedId) = _open(blockedDelta);
        (address freeHolder, uint256 freeId) = _open(-blockedDelta);
        _moveIndex(strandedIndex);
        _assertOutsideBand();
        assertGt(perp.previewPosition(blockedId).unrealizedPnl, 0, "the blocked side is in profit at the new mark");

        _expectCloseRejected(blockedHolder, blockedId, -blockedDelta);
        _expectCloseRejected(blockedHolder, blockedId, -blockedDelta / 2);

        _close(freeHolder, freeId, blockedDelta);
        assertEq(perp.positionOwner(freeId), address(0), "the opposite side should have closed toward the mark");
        assertEq(perp.positions(blockedId).delta.amount0(), blockedDelta, "the blocked side still carries exposure");

        _moveIndex(INITIAL_INDEX);
        _close(blockedHolder, blockedId, -blockedDelta);
        assertEq(perp.positionOwner(blockedId), address(0), "the close should go through once the band re-centres");
    }

    /// @dev Opens `perpDelta` with deep margin and no fee cap, as taker 1 when buying and taker 2 when selling.
    function _open(int256 perpDelta) internal returns (address holder, uint256 posId) {
        holder = perpDelta > 0 ? users.taker1 : users.taker2;
        posId = openTaker(takerParams(holder, DEEP_MARGIN, perpDelta, type(uint256).max));
    }

    /// @dev Expects the band to reject opening `perpDelta`, as taker 1 when buying and taker 2 when selling.
    function _expectRejected(int256 perpDelta) internal {
        address holder = perpDelta > 0 ? users.taker1 : users.taker2;
        OpenTakerParams memory params = takerParams(holder, DEEP_MARGIN, perpDelta);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        vm.prank(holder);
        perp.openTaker(params);
    }

    function _close(address holder, uint256 posId, int256 perpDelta) internal {
        vm.prank(holder);
        perp.adjustTaker(adjustTakerParams(posId, 0, perpDelta, true));
    }

    function _expectCloseRejected(address holder, uint256 posId, int256 perpDelta) internal {
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        _close(holder, posId, perpDelta);
    }

    /// @dev Settles the new index into the cached rates, so the mark the helpers read matches the one swaps see.
    function _moveIndex(uint256 newIndex) internal {
        updateBeacon(newIndex);
        perp.touch();
    }

    function _setBound(uint256 newBound) internal {
        vm.prank(users.owner);
        priceImpact.setPriceImpactBound(newBound);
    }

    function _ammPrice() internal view returns (uint256 ammPrice) {
        (,, ammPrice,) = perp.poolState();
    }

    function _mark() internal view returns (uint256) {
        return perp.rates().lastMark;
    }

    function _lowerBound() internal view returns (uint256) {
        return _mark().mulWad(WAD - priceImpact.priceImpactBound());
    }

    function _upperBound() internal view returns (uint256) {
        return _mark().mulWad(WAD + priceImpact.priceImpactBound());
    }

    function _divergence() internal view returns (uint256) {
        (uint256 amm, uint256 mark) = (_ammPrice(), _mark());
        return amm > mark ? amm - mark : mark - amm;
    }

    function _assertOutsideBand() internal view {
        uint256 amm = _ammPrice();
        assertTrue(amm > _upperBound() || amm < _lowerBound(), "the amm should be outside the band");
    }
}
