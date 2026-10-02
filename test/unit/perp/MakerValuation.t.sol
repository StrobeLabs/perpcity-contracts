// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SettableMarginRatios} from "../../utils/PerpTestModules.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Fees} from "src/modules/Fees.sol";
import {Funding} from "src/modules/Funding.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";

/// @dev Maker valuation under production modules and ratios (2% band and premium clamp, maker 100/90/80%). The victim
/// is a one-tick-spacing range just above the $50 opening price, inside the band. Its crossing history is a rally
/// through the range, a partial exit while the range holds only USD, and a return to the mark, which leaves a perp
/// debt larger than the remaining range can hold. The value must count that whole debt: the remaining range sells its
/// perps on the next rally, so valuing only the uncovered part understates the position and moves with the pool.
contract MakerValuationTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    int24 internal constant VICTIM_LOWER = 39150; // ~$50.14
    int24 internal constant VICTIM_UPPER = 39180; // ~$50.29
    int24 internal constant VICTIM_MID = 39165;
    int24 internal constant ABOVE_VICTIM = 39210; // ~$50.44, below the next range boundary at 39240
    uint128 internal constant VICTIM_UNIT = 472_000_000_000; // ~100 perps across the victim range

    Perp internal perp;
    SettableMarginRatios internal ratios;
    uint256[] internal makerIds;
    uint256 internal holderNonce;
    uint256 internal openingMark;

    address internal trader = makeAddr("trader");
    address internal attacker = makeAddr("attacker");

    function setUp() public override {
        super.setUp();
        ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.1e6, 0.07e6, 0.04e6);
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.pricing = new Pricing(address(this), 0.02e18);
        m.priceImpact = new PriceImpact(address(this), 0.02e18);
        m.funding = new Funding(address(this), 0.05e18, 1e18);
        m.fees = new Fees(
            address(this),
            100,
            1000,
            Fees.LpFeeConfig({
                startFee: 5000,
                targetFee: 100,
                liquidityDecay: 15000000,
                volatilityScaler: 200000,
                maxFeeMultiplier: 1500000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            5000
        );
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, "makerValuation", openWithdrawalConfig()
            )
        );

        uint256 depth = _openMaker(36000, 42000, 5e11, 2_000_000e6); // spans the price
        _openMaker(37200, 39090, 5e11, 2_000_000e6); // below the price: backs long closes
        _openMaker(39240, 41010, 5e11, 2_000_000e6); // above the victim: backs short closes
        openingMark = perp.previewPosition(depth).markPrice;
    }

    /*//////////////////////////////////////////////////////////////////////////
                             SAME-TRANSACTION AMM PUSHES
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev A push through the victim's range at a fixed mark sells the perps it holds. They were already part of its
    /// debt, so its value does not move and its health cannot drop: no liquidation, no backstop seizure. Valuing only
    /// the uncovered short let the owner withdraw to half the true requirement and let this push halve its health.
    function test_makerValue_PushThroughRangeCannotCreateEligibility() public {
        uint256 victim = _openVictim(2 * VICTIM_UNIT);
        _crossWithPartialExit(victim, VICTIM_UNIT);
        _withdrawToInit(victim);
        PositionPreview memory before = perp.previewPosition(victim);

        _moveTo(TickMath.getSqrtPriceAtTick(ABOVE_VICTIM), attacker);

        PositionPreview memory pushed = perp.previewPosition(victim);
        assertEq(pushed.markPrice, before.markPrice, "the mark is fixed");
        assertEq(pushed.value, before.value, "the push moved the value");
        assertGe(pushed.equity, before.equity, "the push lowered equity");
        assertFalse(pushed.liquidatable, "the push made the victim liquidatable");
        assertFalse(pushed.backstoppable, "the push made the victim backstoppable");

        uint128 liquidity = perp.makerDetails(victim).liquidity;
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(victim, LIQUIDATION_FEE_RECIPIENT, liquidity / 10);

        deal(USDC, attacker, BACKSTOP_MARGIN);
        vm.startPrank(attacker);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopMaker(victim, BACKSTOP_MARGIN, attacker, EXPIRE_AFTER);
        vm.stopPrank();
    }

    /// @dev The converse: a sell through the range buys perps back into it, and that must not shrink the value of a
    /// maker that is liquidatable at the mark.
    function test_makerValue_PushThroughRangeCannotRemoveEligibility() public {
        uint256 victim = _openVictim(2 * VICTIM_UNIT);
        _moveTo(TickMath.getSqrtPriceAtTick(ABOVE_VICTIM), trader);
        vm.prank(perp.positionOwner(victim));
        perp.adjustMaker(AdjustMakerParams(victim, 0, -int128(VICTIM_UNIT), 0, 0, EXPIRE_AFTER));

        ratios.setMakerMarginRatios(1.2e6, 1.1e6, 0.5e6);
        PositionPreview memory before = perp.previewPosition(victim);
        assertTrue(before.liquidatable, "victim starts liquidatable");

        _moveTo(uint160(openingMark.mulSqrt(Q96)), trader);

        PositionPreview memory pushed = perp.previewPosition(victim);
        assertEq(pushed.value, before.value, "the push moved the value");
        assertTrue(pushed.liquidatable, "the push rescued the victim");

        uint128 liquidity = perp.makerDetails(victim).liquidity;
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(victim, LIQUIDATION_FEE_RECIPIENT, liquidity / 2);
    }

    /// @dev Issue shape without history: a wide range deposited from below, the index up 3x and the pool bought to the
    /// mark, then a +1.9% in-band push. The range still holds perps it will sell, so it is valued at its full debt and
    /// the push cannot tip it over the liquidation line.
    function test_makerValue_PushInsideDeepRangeCannotCreateEligibility() public {
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), perp.modules(), EMA_WINDOW, LATENCY, "deep", openWithdrawalConfig()
            )
        );
        delete makerIds;
        _openMaker(36870, 55020, 1e9, 1_000_000e6);
        _openMaker(30000, 39000, 5e9, 1_000_000e6);
        _openMaker(55020, 60000, 1e10, 1_000_000e6);
        uint256 victim = _openMaker(39150, 52980, 1e9, 4_000e6);

        updateBeacon(INITIAL_INDEX * 3);
        uint256 mark = perp.previewPosition(victim).markPrice;
        _moveTo(uint160(mark.mulSqrt(Q96)), trader);
        _topUpTo(victim, 0.9025e6);

        PositionPreview memory before = perp.previewPosition(victim);
        assertFalse(before.liquidatable, "victim starts healthy");

        _moveTo(uint160(mark.mulWad(1.019e18).mulSqrt(Q96)), attacker);

        PositionPreview memory pushed = perp.previewPosition(victim);
        assertEq(pushed.markPrice, mark, "the mark is fixed");
        assertEq(pushed.value, before.value, "the push moved the value");
        assertFalse(pushed.liquidatable, "the push made the victim liquidatable");
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  CROSSING HISTORY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Taking liquidity off while the range holds only USD leaves the perps it sold as debt. When the price
    /// returns, the smaller range holds perps again and sells them on the next rally, so the history lowers neither
    /// the value nor the margin requirement.
    function test_makerValue_CrossingHistoryFreesNoMargin() public {
        uint256 victim = _openVictim(3 * VICTIM_UNIT);
        PositionPreview memory opened = perp.previewPosition(victim);

        _crossWithPartialExit(victim, 2 * VICTIM_UNIT);

        PositionPreview memory pv = perp.previewPosition(victim);
        assertEq(pv.value, _perpDebtAtMark(victim, pv.markPrice), "a crossed range is valued at its debt");
        assertEq(pv.value, opened.value, "the history lowered the value");

        int128 third = int128(uint128(position(perp, victim).margin / 3));
        address owner = perp.positionOwner(victim);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(owner);
        perp.adjustMaker(AdjustMakerParams(victim, -third, 0, 0, 0, EXPIRE_AFTER));
    }

    /// @dev Liquidity added below the range deposits perps the maker now owes. Against a historical short the value must
    /// rise by their notional, so the add needs margin; with the uncovered form it rode on the existing requirement.
    function test_makerValue_AddAgainstHistoryRequiresMargin() public {
        uint256 victim = _openVictim(3 * VICTIM_UNIT);
        _crossWithPartialExit(victim, 2 * VICTIM_UNIT);
        address owner = perp.positionOwner(victim);

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(owner);
        perp.adjustMaker(
            AdjustMakerParams(victim, 0, int128(VICTIM_UNIT), type(uint256).max, type(uint256).max, EXPIRE_AFTER)
        );

        PositionPreview memory before = perp.previewPosition(victim);
        int256 debtBefore = position(perp, victim).delta.amount0();
        uint128 margin = uint128(before.value / 2);
        deal(USDC, owner, margin);
        vm.prank(owner);
        perp.adjustMaker(
            AdjustMakerParams(
                victim, int128(margin), int128(VICTIM_UNIT), type(uint256).max, type(uint256).max, EXPIRE_AFTER
            )
        );

        uint256 deposited = uint256(debtBefore - position(perp, victim).delta.amount0());
        assertApproxEqAbs(
            perp.previewPosition(victim).value,
            before.value + deposited.fullMulDiv(before.markPrice, Q96),
            1,
            "the add must raise the value by the perps it deposited"
        );
    }

    /// @dev A liquidatable maker with crossing history, priced inside its range: every partial liquidation removes perps
    /// the range would sell, so it lowers the debt and improves health. With the uncovered form the value ignored the
    /// removal and every partial reverted HealthNotImproved.
    function test_makerValue_PartialLiquidationsImproveCrossedMaker() public {
        uint256 victim = _openVictim(2 * VICTIM_UNIT);
        _crossWithPartialExit(victim, VICTIM_UNIT);
        _moveTo(TickMath.getSqrtPriceAtTick(VICTIM_MID), trader);
        ratios.setMakerMarginRatios(1.6e6, 1.5e6, 0.5e6);

        PositionPreview memory before = perp.previewPosition(victim);
        assertTrue(before.liquidatable, "victim starts liquidatable");
        uint128 liquidity = perp.makerDetails(victim).liquidity;
        uint8[4] memory pcts = [1, 25, 50, 99];
        for (uint256 i; i < pcts.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            vm.prank(LIQUIDATOR);
            perp.liquidateMaker(victim, LIQUIDATION_FEE_RECIPIENT, liquidity * pcts[i] / 100);
            assertGt(_health(perp.previewPosition(victim)), _health(before), "partial liquidation did not help");
            vm.revertToState(snapshot);
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                           MARK-BASED MAKER LIQUIDATION FEE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev A sell that fills the range with perps must not inflate the nominal maker liquidation fee. Fee inventory
    /// is taken at the mark clamped into the range; live equity and live value stay on the pool. Crossing history puts
    /// the victim on the debt floor so a full mark-based removal returns no perps (range entirely below the mark) and
    /// the fee is zero. Init is lowered only long enough to withdraw to the 90.25% cushion, then restored — the
    /// position is allowed to sit between liq and init until the next voluntary action.
    function test_makerLiqFee_PoolPushCannotInflateFeeOrCreateEligibility() public {
        uint256 victim = _openVictim(2 * VICTIM_UNIT);
        _crossWithPartialExit(victim, VICTIM_UNIT);

        updateBeacon(INITIAL_INDEX * 10059 / 10000);
        uint256 mark = perp.previewPosition(victim).markPrice;
        _moveTo(uint160(mark.mulSqrt(Q96)), trader);
        (int24 tickAbove,,,) = perp.poolState();
        assertGt(tickAbove, VICTIM_UPPER, "pool must sit above the victim range");

        // Admit a withdraw to the issue's 90.25% cushion, then restore init above liq.
        ratios.setMakerMarginRatios(0.9025e6, 0.9e6, 0.8e6);
        _withdrawToHealth(victim, 0.9025e6);
        ratios.setMakerMarginRatios(1e6, 0.9e6, 0.8e6);

        PositionPreview memory atMark = perp.previewPosition(victim);
        assertEq(atMark.nominalLiqFee, 0, "mark-based full close fee must be 0 above the range");
        assertFalse(atMark.liquidatable, "cushion above liq must not be liquidatable at the mark");
        uint256 healthAtMark = _health(atMark);

        _moveTo(TickMath.getSqrtPriceAtTick(VICTIM_LOWER - 30), attacker);

        PositionPreview memory pushed = perp.previewPosition(victim);
        assertEq(pushed.markPrice, atMark.markPrice, "the mark is fixed");
        assertEq(pushed.value, atMark.value, "debt floor keeps value fixed");
        assertGe(_health(pushed), healthAtMark, "raw health must not fall on the push");
        assertEq(pushed.nominalLiqFee, 0, "push must not inflate the mark-based fee");
        assertFalse(pushed.liquidatable, "push must not create liquidation eligibility");

        uint128 liquidity = perp.makerDetails(victim).liquidity;
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(victim, LIQUIDATION_FEE_RECIPIENT, liquidity);

        assertFalse(perp.previewPosition(victim).liquidatable, "preview must match the reverted liquidate");
        assertEq(
            perp.previewPosition(victim).nominalLiqFee,
            atMark.nominalLiqFee,
            "preview nominal fee is the mark-based full-close fee"
        );
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    function _health(PositionPreview memory pv) internal pure returns (uint256) {
        return pv.equity <= 0 ? 0 : uint256(pv.equity).fullMulDiv(1e18, pv.value);
    }

    function _perpDebtAtMark(uint256 posId, uint256 mark) internal view returns (uint256) {
        int256 amount0 = position(perp, posId).delta.amount0();
        return amount0 < 0 ? uint256(-amount0).fullMulDiv(mark, Q96) : 0;
    }

    function _openMaker(int24 lower, int24 upper, uint128 liquidity, uint128 margin) internal returns (uint256 posId) {
        address holder = address(uint160(0xBEEF0000 + ++holderNonce));
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), type(uint256).max);
        posId = perp.openMaker(
            OpenMakerParams(holder, margin, lower, upper, liquidity, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
        vm.stopPrank();
        makerIds.push(posId);
    }

    /// @dev The victim range above the price holds only perps; margined at 101% of its opening value.
    function _openVictim(uint128 liquidity) internal returns (uint256) {
        (uint256 perps,) = LiqAmts.getAmountsForLiquidity(
            0, TickMath.getSqrtPriceAtTick(VICTIM_LOWER), TickMath.getSqrtPriceAtTick(VICTIM_UPPER), liquidity
        );
        uint128 margin = perps.fullMulDiv(openingMark, Q96).fullMulDiv(101, 100).toUint128();
        return _openMaker(VICTIM_LOWER, VICTIM_UPPER, liquidity, margin);
    }

    /// @dev A rally carries the price through the victim's range, the victim takes `removed` liquidity off while the
    /// range holds only USD, and the price returns to the mark, so the remaining range buys its perps back.
    function _crossWithPartialExit(uint256 victim, uint128 removed) internal {
        _moveTo(TickMath.getSqrtPriceAtTick(ABOVE_VICTIM), trader);
        vm.prank(perp.positionOwner(victim));
        perp.adjustMaker(AdjustMakerParams(victim, 0, -int128(removed), 0, 0, EXPIRE_AFTER));
        _moveTo(uint160(openingMark.mulSqrt(Q96)), trader);
    }

    /// @dev Withdraws toward a target cash-backed health (= admission / value), less 1 USDC. The live init ratio
    /// must already admit that level — lower it first if the target sits between liq and the configured init.
    function _withdrawToHealth(uint256 posId, uint256 health) internal {
        PositionPreview memory pv = perp.previewPosition(posId);
        int256 admission = pv.unrealizedPnl < 0 ? pv.settledMargin + pv.unrealizedPnl : pv.settledMargin;
        int256 excess = admission - pv.value.fullMulDiv(health, E6).toInt256() - 1e6;
        if (excess <= 0) return;
        vm.prank(perp.positionOwner(posId));
        perp.adjustMaker(AdjustMakerParams(posId, -excess.toInt128(), 0, 0, 0, EXPIRE_AFTER));
    }

    /// @dev Withdraws all margin the initial-margin gate admits, less 1 USDC.
    function _withdrawToInit(uint256 posId) internal {
        PositionPreview memory pv = perp.previewPosition(posId);
        int256 admission = pv.unrealizedPnl < 0 ? pv.settledMargin + pv.unrealizedPnl : pv.settledMargin;
        int256 excess = admission - pv.value.toInt256() - 1e6;
        if (excess <= 0) return;
        vm.prank(perp.positionOwner(posId));
        perp.adjustMaker(AdjustMakerParams(posId, -excess.toInt128(), 0, 0, 0, EXPIRE_AFTER));
    }

    function _topUpTo(uint256 posId, uint256 health) internal {
        PositionPreview memory pv = perp.previewPosition(posId);
        int256 needed = pv.value.fullMulDiv(health, E6).toInt256() - pv.equity;
        if (needed <= 0) return;
        address owner = perp.positionOwner(posId);
        deal(USDC, owner, uint256(needed));
        vm.prank(owner);
        perp.adjustMaker(AdjustMakerParams(posId, needed.toInt128(), 0, 0, 0, EXPIRE_AFTER));
    }

    /// @dev Perps the tracked ranges hold between two sqrt prices at their live liquidity.
    function _perpsBetween(uint160 a, uint160 b) internal view returns (uint256 perps) {
        (uint160 lo, uint160 hi) = a < b ? (a, b) : (b, a);
        for (uint256 i; i < makerIds.length; ++i) {
            Maker memory mk = perp.makerDetails(makerIds[i]);
            if (mk.liquidity == 0) continue;
            uint160 x = uint160(FixedPointMathLib.max(lo, TickMath.getSqrtPriceAtTick(mk.tickLower)));
            uint160 y = uint160(FixedPointMathLib.min(hi, TickMath.getSqrtPriceAtTick(mk.tickUpper)));
            if (x < y) perps += SqrtPriceMath.getAmount0Delta(x, y, mk.liquidity, false);
        }
    }

    /// @dev Moves the pool to `target` with one overmargined taker trade by `who`.
    function _moveTo(uint160 target, address who) internal returns (uint256 posId) {
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint256 perps = _perpsBetween(sqrtPrice, target);
        uint256 highSqrt = FixedPointMathLib.max(sqrtPrice, target);
        uint128 margin = (perps.fullMulDiv(highSqrt.fullMulDiv(highSqrt, Q96), Q96) / 4 + 100e6).toUint128();
        deal(USDC, who, margin);
        int256 perpDelta = target > sqrtPrice ? perps.toInt256() : -perps.toInt256();
        vm.startPrank(who);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams(
                who, margin, perpDelta, perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT, type(uint256).max, EXPIRE_AFTER
            )
        );
        vm.stopPrank();
    }
}
