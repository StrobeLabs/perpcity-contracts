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

    /// @dev Measured against the setUp liquidity. From the $50 start: +2 lands at ~$52.07, +4 at ~$56.31, -1 at
    /// ~$49.01, -2 at ~$48.05, -3 at ~$46.40, -4 at ~$44.74 and -5 at ~$43.17.
    int256 internal constant BUY_SMALL = 1e6;
    int256 internal constant BUY_INSIDE_BAND = 2e6;
    int256 internal constant BUY_ABOVE_BAND = 4e6;
    int256 internal constant SELL_SMALL = -1e6;
    int256 internal constant SELL_INSIDE_BAND = -2e6;
    int256 internal constant SELL_ACROSS_MARK = -3e6;
    int256 internal constant SELL_BELOW_BAND = -4e6;
    int256 internal constant SELL_ACROSS_LOWER_BOUND = -5e6;

    address internal moduleOwner = makeAddr("MODULE_OWNER");
    address internal bigMaker = makeAddr("BIG_MAKER");

    Pricing internal pricingModule;
    PriceImpact internal priceImpactModule;
    Perp internal perp;
    uint256 internal traderNonce;

    function setUp() public override {
        super.setUp();

        pricingModule = new Pricing(moduleOwner, MAX_PREMIUM_RATIO);
        priceImpactModule = new PriceImpact(moduleOwner, PRICE_IMPACT_BOUND);

        Modules memory bandModules = modules;
        bandModules.pricing = pricingModule;
        bandModules.priceImpact = priceImpactModule;

        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), bandModules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        _openMaker(MAKER_1_OPENER, maker1Params);
        _openMaker(MAKER_2_OPENER, maker2Params);

        OpenMakerParams memory deepMaker = maker2Params;
        deepMaker.holder = bigMaker;
        deepMaker.liquidity = 300000000;
        deepMaker.margin = 2000e6;
        _openMaker(bigMaker, deepMaker);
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

    /// @dev Convergence is allowed to overshoot the mark, so long as it stops inside the far bound.
    function test_ammAboveBand_CorrectiveSwapMayCrossTheMark() public {
        _setBound(0.05e18);
        _moveIndex(INITIAL_INDEX * 47 / 50);
        assertGt(_ammPrice(), _upperBound(), "the amm should start above the band");

        _open(SELL_ACROSS_MARK);

        assertLt(_ammPrice(), _mark(), "the corrective swap should have crossed the mark");
    }

    function test_ammAboveBand_CorrectiveSwapCannotCrossTheOppositeBound() public {
        _setBound(0.05e18);
        _moveIndex(INITIAL_INDEX * 47 / 50);

        _expectRejected(SELL_ACROSS_LOWER_BOUND);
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

    /// @dev Out-of-band divergence can only shrink, and the opposite direction stays closed while it lasts.
    function test_repeatedSwapsCannotWorsenDivergence() public {
        _moveIndex(INITIAL_INDEX / 2);

        for (uint256 i; i < 3; ++i) {
            uint256 ammBefore = _ammPrice();

            _expectRejected(BUY_SMALL);

            _open(SELL_SMALL);
            assertLt(_ammPrice(), ammBefore, "each accepted swap must reduce the divergence");
            assertGt(_ammPrice(), _upperBound(), "the amm should still be outside the band");
        }
    }

    /// @dev The ratchet the old emaAmm anchor left open: buying to the top of the band and letting the EMA follow
    /// cannot carry the amm past index * (1 + m) * (1 + bound), because the mark is itself capped at (1 + m).
    function test_ammCannotRatchetPastTheCombinedBound() public {
        _setPremiumRatio(0.02e18);
        _setBound(0.02e18);

        uint256 cap = INITIAL_INDEX.mulWad(1.02e18).mulWad(1.02e18);

        for (uint256 i; i < 5; ++i) {
            _tryOpen(0.5e6);
            skip(1 days);
            perp.touch();

            assertLe(perp.rates().lastMark, INITIAL_INDEX.mulWad(1.02e18), "mark exceeded the index premium bound");
            assertLe(_ammPrice(), cap, "amm exceeded index * (1 + m) * (1 + delta)");
        }
    }

    /* LIQUIDATION IN THE CORRECTIVE DIRECTION */

    /// @dev The distressed side is the corrective side: an index drop leaves the amm above the band, and closing a
    /// long sells into it.
    function test_liquidatingALongSellsTowardTheMark() public {
        uint256 posId = _openThin(1e6, 8e6);
        _moveIndex(INITIAL_INDEX * 4 / 5);

        assertGt(_ammPrice(), _upperBound(), "the amm should sit above the band");
        assertTrue(perp.previewPosition(posId).liquidatable, "the long should be liquidatable");

        uint256 ammBefore = _ammPrice();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, _fullTakerAmount(posId));

        assertEq(position(perp, posId).delta.amount0(), 0, "the liquidation should have closed the position");
        assertLt(_ammPrice(), ammBefore, "the liquidating sell should have moved the amm toward the mark");
    }

    /// @dev The mirror case: an index jump leaves the amm below the band, and closing a short buys into it.
    function test_liquidatingAShortBuysTowardTheMark() public {
        uint256 posId = _openThin(-1e6, 8e6);
        _moveIndex(INITIAL_INDEX * 6 / 5);

        assertLt(_ammPrice(), _lowerBound(), "the amm should sit below the band");
        assertTrue(perp.previewPosition(posId).liquidatable, "the short should be liquidatable");

        uint256 ammBefore = _ammPrice();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, _fullTakerAmount(posId));

        assertEq(position(perp, posId).delta.amount0(), 0, "the liquidation should have closed the position");
        assertGt(_ammPrice(), ammBefore, "the liquidating buy should have moved the amm toward the mark");
    }

    /* HELPERS */

    /// @dev Just enough margin to clear the initial ratio, so a later index move makes the position liquidatable.
    function _openThin(int256 perpDelta, uint128 margin) internal returns (uint256 posId) {
        address trader = address(uint160(uint256(keccak256(abi.encode("THIN_TRADER", traderNonce++)))));

        deal(USDC, trader, margin);
        vm.startPrank(trader);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: trader,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _fullTakerAmount(uint256 posId) internal view returns (uint128) {
        int128 amount0 = position(perp, posId).delta.amount0();
        return uint128(amount0 < 0 ? -amount0 : amount0);
    }

    function _openMaker(address opener, OpenMakerParams memory params) internal {
        deal(USDC, opener, params.margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), params.margin);
        perp.openMaker(params);
        vm.stopPrank();
    }

    /// @dev Each trade uses a fresh account, so sizing never has to account for an existing position. Funding
    /// happens here, ahead of the call under test, so a vm.expectRevert in the caller lands on openTaker itself.
    function _fund(int256 perpDelta) internal returns (address trader, OpenTakerParams memory params) {
        uint128 margin = 500e6;
        trader = address(uint160(uint256(keccak256(abi.encode("TRADER", traderNonce++)))));

        deal(USDC, trader, margin);
        vm.prank(trader);
        USDC.safeApprove(address(perp), margin);

        params = OpenTakerParams({
            holder: trader,
            margin: margin,
            perpDelta: perpDelta,
            amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });
    }

    function _open(int256 perpDelta) public {
        (address trader, OpenTakerParams memory params) = _fund(perpDelta);
        vm.prank(trader);
        perp.openTaker(params);
    }

    function _expectRejected(int256 perpDelta) internal {
        (address trader, OpenTakerParams memory params) = _fund(perpDelta);
        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(trader);
        perp.openTaker(params);
    }

    function _tryOpen(int256 perpDelta) internal returns (bool opened) {
        try this._open(perpDelta) {
            return true;
        } catch {
            return false;
        }
    }

    /// @dev Settles the new index into the cached rates, so the mark the helpers read matches the one swaps see.
    function _moveIndex(uint256 newIndex) internal {
        updateBeacon(newIndex);
        perp.touch();
    }

    function _setBound(uint256 newBound) internal {
        vm.prank(moduleOwner);
        priceImpactModule.setPriceImpactBound(newBound);
    }

    function _setPremiumRatio(uint256 newRatio) internal {
        vm.prank(moduleOwner);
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
}
