// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {WidePriceImpact} from "../../utils/PerpTestModules.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

/// @dev End-to-end coverage for the default Pricing module in a live market. The rest of the suite runs against
/// the mock module, which still averages in the live amm price, so these cases deploy the real one.
///
/// The band is opened up here: anchored to the mark, it refuses exactly the amm pushes these cases rely on once the
/// index has moved. Removing that gate keeps each case a statement about the mark alone.
contract BoundedMarkPriceTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    uint256 internal constant MAX_PREMIUM_RATIO = 0.1e18;

    /// @dev Beacon levels as a fraction of INITIAL_INDEX. At 19/25 ($38) the long clears its liquidation
    /// threshold on the bounded mark ($41.80) but not on the bare index; at 18/25 ($36) it fails both.
    uint256 internal constant HEALTHY_LONG_NUM = 19;
    uint256 internal constant LIQUIDATABLE_LONG_NUM = 18;

    Pricing internal pricingModule;

    function setUp() public override {
        super.setUp();

        pricingModule = new Pricing(users.owner, MAX_PREMIUM_RATIO);
        Modules memory boundedModules = modules;
        boundedModules.pricing = pricingModule;
        boundedModules.priceImpact = new WidePriceImpact();

        perp = createPerp(boundedModules);

        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    /* MARK COMPOSITION */

    /// @dev With the amm parked at ~$50 and the index at $38, the raw EMA premium is ~$12 and the mark caps out
    /// at index + 10%.
    function test_markPrice_CapsPremiumAtTheIndexRelativeBound() public {
        _settleIndexAt(HEALTHY_LONG_NUM);

        (uint256 index,) = modules.beacon.index();
        uint256 mark = perp.previewPosition(posIds.taker1).markPrice;
        (,, uint256 ammPrice,) = perp.poolState();

        assertEq(mark, index + index.mulWad(MAX_PREMIUM_RATIO), "mark must sit exactly on the +10% bound");
        assertLt(mark, ammPrice, "the capped mark must stay below the unbounded amm price");
    }

    /// @dev Long, short and maker health all read the same module output.
    function test_markPrice_IsSharedByLongShortAndMakerHealth() public {
        _settleIndexAt(HEALTHY_LONG_NUM);

        uint256 longMark = perp.previewPosition(posIds.taker1).markPrice;
        assertEq(perp.previewPosition(posIds.taker2).markPrice, longMark, "short health uses a different mark");
        assertEq(perp.previewPosition(posIds.maker1).markPrice, longMark, "maker health uses a different mark");
    }

    /* SAME-BLOCK AMM MOVES */

    /// @dev The amm is not a mark input and same-block EMAs are frozen (dt == 0), so a swap that moves the pool
    /// leaves every open position's mark, value and equity untouched.
    function test_markPrice_UnchangedBySameBlockAmmMove() public {
        _settleIndexAt(HEALTHY_LONG_NUM);

        PositionPreview memory longBefore = perp.previewPosition(posIds.taker1);
        PositionPreview memory shortBefore = perp.previewPosition(posIds.taker2);
        PositionPreview memory makerBefore = perp.previewPosition(posIds.maker1);

        _pushAmmDown();

        PositionPreview memory longAfter = perp.previewPosition(posIds.taker1);
        PositionPreview memory shortAfter = perp.previewPosition(posIds.taker2);
        PositionPreview memory makerAfter = perp.previewPosition(posIds.maker1);

        assertEq(longAfter.markPrice, longBefore.markPrice, "long mark moved with the amm");
        assertEq(shortAfter.markPrice, shortBefore.markPrice, "short mark moved with the amm");
        assertEq(makerAfter.markPrice, makerBefore.markPrice, "maker mark moved with the amm");
        assertEq(longAfter.value, longBefore.value, "long position value moved with the amm");
        assertEq(longAfter.equity, longBefore.equity, "long equity moved with the amm");
        assertEq(shortAfter.equity, shortBefore.equity, "short equity moved with the amm");
        // the maker's value is deliberately not asserted: a swap through its range rewrites its pool inventory,
        // which is real exposure rather than a mark artifact
    }

    /// @dev An adversarial swap right before a liquidation cannot make a healthy position eligible, in either
    /// direction. `PositionPreview.liquidatable` and `backstoppable` mirror the gates inside liquidate* and
    /// backstop*, and the long and maker paths are also exercised against the real calls. The up-push is the case
    /// that matters for the maker: it walks the range, which sells perps for USD, and that inventory swap must not
    /// inflate the maker's value at the frozen mark.
    function test_liquidation_SameBlockAmmMoveDownCannotCreateEligibility() public {
        _settleIndexAt(HEALTHY_LONG_NUM);
        _assertNothingEligible("positions must start healthy");

        _pushAmmDown();

        _assertNothingEligible("amm move down created eligibility");
    }

    function test_liquidation_SameBlockAmmMoveUpCannotCreateEligibility() public {
        _settleIndexAt(HEALTHY_LONG_NUM);
        _assertNothingEligible("positions must start healthy");

        _pushAmmUp();

        _assertNothingEligible("amm move up created eligibility");
    }

    /// @dev The converse: a same-block amm move cannot rescue an already-eligible position.
    function test_liquidation_SameBlockAmmMoveCannotRemoveEligibility() public {
        _settleIndexAt(LIQUIDATABLE_LONG_NUM);
        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "long must start liquidatable");

        _pushAmmUp();

        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "amm move rescued the long");

        uint128 takerAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, takerAmount);

        assertEq(position(perp, posIds.taker1).delta.amount0(), 0, "liquidation must still close the position");
    }

    /* EMA-PACED MARK MOVEMENT */

    /// @dev The amm can still reach the mark, but only once the EMA absorbs the move, and never past the bound.
    function test_markPrice_TracksAmmOnlyThroughEmaAccumulation() public {
        skip(1 days);
        perp.touch();

        (uint256 index,) = modules.beacon.index();
        uint256 markBefore = perp.previewPosition(posIds.taker1).markPrice;
        // the opening trades leave a few wei of EMA premium behind, so the start only rounds to the index
        assertApproxEqRel(markBefore, index, 0.0001e18, "mark should start at the index with the amm at parity");

        _pushAmmUp();
        assertEq(perp.previewPosition(posIds.taker1).markPrice, markBefore, "same-block amm move leaked into the mark");

        skip(1 hours);
        perp.touch();

        uint256 markAfter = perp.previewPosition(posIds.taker1).markPrice;
        assertGt(markAfter, markBefore, "the EMA should carry the sustained premium into the mark");
        assertLe(markAfter, index + index.mulWad(MAX_PREMIUM_RATIO), "mark escaped the index-relative bound");
    }

    /* MODULE RECONFIGURATION */

    /// @dev The stored ratio is read on every call, so tightening it reprices positions that are already open,
    /// with no beacon update and no EMA movement.
    function test_maxPremiumRatioUpdate_ImmediatelyMovesHealthAndEligibility() public {
        _settleIndexAt(HEALTHY_LONG_NUM);

        (uint256 index,) = modules.beacon.index();
        PositionPreview memory before = perp.previewPosition(posIds.taker1);
        assertEq(before.markPrice, index + index.mulWad(MAX_PREMIUM_RATIO), "mark must start on the +10% bound");
        assertFalse(before.liquidatable, "long must start healthy under the 10% bound");

        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(0);

        PositionPreview memory afterUpdate = perp.previewPosition(posIds.taker1);
        assertEq(afterUpdate.markPrice, index, "a zero ratio must pin the mark to the index");
        assertLt(afterUpdate.equity, before.equity, "the tighter bound must reprice the long's equity");
        assertTrue(afterUpdate.liquidatable, "the tighter bound must make the long liquidatable");

        uint128 takerAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, takerAmount);
    }

    /* EXECUTION VS MARK */

    /// @dev Only risk accounting moves to the bounded mark. Closing still settles from the pool's BalanceDelta,
    /// so the holder is paid the amm price (~$50) rather than the mark ($41.80): a mark-settled close would have
    /// returned exactly the previewed equity, and the actual payout exceeds it by the mark-vs-amm gap on this
    /// size, less swap fees and slippage.
    function test_closeRealizesTheAmmDeltaNotTheMark() public {
        _settleIndexAt(HEALTHY_LONG_NUM);

        (,, uint256 ammPrice,) = perp.poolState();
        PositionPreview memory pre = perp.previewPosition(posIds.taker1);
        assertLt(pre.markPrice, ammPrice.mulWad(0.9e18), "the case only bites while mark and amm diverge");

        int256 size = position(perp, posIds.taker1).delta.amount0();
        uint256 gap = uint256(size).fullMulDiv(ammPrice - pre.markPrice, Q96);

        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: -size,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-size),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(position(perp, posIds.taker1).delta.amount0(), 0, "the close must zero the exposure");

        uint256 payout = USDC.balanceOf(users.taker1) - balanceBefore;
        assertGt(payout, uint256(pre.equity), "the close must not settle at the bounded mark");
        assertApproxEqRel(payout, uint256(pre.equity) + gap, 0.1e18, "the close must settle at the amm price");
    }

    /* HELPERS */

    /// @dev Drops the beacon to `num/25` of the opening index and settles the EMAs against it, leaving the amm
    /// parked where the opening trades left it.
    function _settleIndexAt(uint256 num) internal {
        moveIndexAndSettle(perp, INITIAL_INDEX * num / 25, 1 days);
    }

    function _pushAmmDown() internal {
        (,, uint256 before,) = perp.poolState();
        _attackerSwap(-1e6);
        (,, uint256 afterSwap,) = perp.poolState();
        assertLt(afterSwap, before.mulWad(0.98e18), "the swap must actually move the amm down");
    }

    function _pushAmmUp() internal {
        (,, uint256 before,) = perp.poolState();
        _attackerSwap(1e6);
        (,, uint256 afterSwap,) = perp.poolState();
        assertGt(afterSwap, before.mulWad(1.02e18), "the swap must actually move the amm up");
    }

    /// @dev Opens a heavily overmargined taker purely to move the pool price inside the price-impact band.
    function _attackerSwap(int256 perpDelta) internal {
        openTaker(
            OpenTakerParams({
                holder: users.attacker,
                margin: 500e6,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(perpDelta),
                deadline: EXPIRE_AFTER
            })
        );
    }

    /// @dev Every position's preview reports neither eligibility, the maker is sized by its live inventory at the
    /// mark, and the real gates agree: liquidation and backstop revert for the long and the maker. The maker
    /// liquidation is partial so utilization never binds.
    function _assertNothingEligible(string memory reason) internal {
        uint256[3] memory ids = [posIds.taker1, posIds.taker2, posIds.maker1];
        for (uint256 i; i < ids.length; ++i) {
            PositionPreview memory pv = perp.previewPosition(ids[i]);
            assertFalse(pv.liquidatable, string.concat(reason, ": liquidatable"));
            assertFalse(pv.backstoppable, string.concat(reason, ": backstoppable"));
        }

        PositionPreview memory maker = perp.previewPosition(posIds.maker1);
        assertEq(maker.value, _makerInventoryAtMark(maker.markPrice), string.concat(reason, ": maker value"));

        uint128 takerAmount = fullTakerAmount(posIds.taker1);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, takerAmount);

        uint128 liquidityAmount = makerDetails(perp, posIds.maker1).liquidity / 10;
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, liquidityAmount);

        deal(USDC, users.backstopper, BACKSTOP_MARGIN * 2);
        vm.startPrank(users.backstopper);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.stopPrank();
    }

    /// @dev The maker range's live inventory valued at mark, recomputed from pool state. A same-block walk swaps
    /// perps for USD inside the range; the perps it sold must never be added on top of their proceeds.
    function _makerInventoryAtMark(uint256 mark) internal view returns (uint256) {
        Maker memory maker = makerDetails(perp, posIds.maker1);
        (, uint160 sqrtAmmPrice,,) = perp.poolState();
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(
            sqrtAmmPrice,
            TickMath.getSqrtPriceAtTick(maker.tickLower),
            TickMath.getSqrtPriceAtTick(maker.tickUpper),
            maker.liquidity
        );
        return perps.fullMulDiv(mark, Q96) + usd;
    }
}
