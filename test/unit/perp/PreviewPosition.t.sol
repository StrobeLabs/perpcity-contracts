// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";
import {WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

contract PreviewPositionTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    function _accrueSomeTime() internal {
        updateBeacon(INITIAL_INDEX * 21 / 20);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
    }

    /// @dev The preview's settled margin must equal what a same-block no-op settlement writes.
    function test_previewPosition_TakerMatchesSettlement() public {
        _accrueSomeTime();

        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        assertFalse(pv.isMaker);
        assertGt(pv.pendingUtil, 0, "utilization accrued over the idle window");

        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 0));

        Position memory pos = position(perp, posIds.taker1);
        assertGe(pv.settledMargin, 0);
        assertEq(uint256(pos.margin), pv.settledMargin.toUint256(), "preview matches settled margin");
    }

    /// @dev Maker previews settle LP fees, funding, and utilization earnings identically to adjustMaker.
    function test_previewPosition_MakerMatchesSettlement() public {
        _accrueSomeTime();

        PositionPreview memory pv = perp.previewPosition(posIds.maker1);
        assertTrue(pv.isMaker);
        assertGt(pv.pendingLpFees, 0, "lp fees from taker volume");

        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));

        Position memory pos = position(perp, posIds.maker1);
        assertGe(pv.settledMargin, 0);
        assertEq(uint256(pos.margin), pv.settledMargin.toUint256(), "preview matches settled margin");

        // component conservation: settledMargin = stored margin + lp fees + util earnings - funding
        int256 reconstructed =
            pv.settledMargin - pv.pendingLpFees.toInt256() - pv.pendingUtil.toInt256() + pv.pendingFunding;
        assertEq(reconstructed.toUint256(), uint256(MAKER_1_MARGIN), "components reconcile to the raw stored margin");
    }

    /// @dev The liquidatable flag mirrors liquidateTaker's eligibility gate.
    function test_previewPosition_LiquidatableAgreesWithLiquidateTaker() public {
        // healthy: preview says not liquidatable and liquidation reverts
        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        assertFalse(pv.liquidatable);
        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        // crash: preview says liquidatable and liquidation succeeds
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);

        pv = perp.previewPosition(posIds.taker1);
        assertTrue(pv.liquidatable);
        assertTrue(pv.backstoppable, "underwater position is below the backstop threshold too");
        assertLt(pv.equity, 0, "deeply underwater in this scenario");
        assertFalse(pv.meetsInitialMargin);

        perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);
    }

    /// @dev Preview must not mutate state: cumulatives, rates, and stored positions are untouched.
    function test_previewPosition_IsReadOnly() public {
        _accrueSomeTime();

        Cumulatives memory cumlsBefore = perp.cumulatives();
        Rates memory ratesBefore = perp.rates();
        Position memory posBefore = position(perp, posIds.maker1);

        PositionPreview memory first = perp.previewPosition(posIds.maker1);
        PositionPreview memory second = perp.previewPosition(posIds.maker1);

        assertEq(first.settledMargin, second.settledMargin);
        assertEq(first.equity, second.equity);

        Cumulatives memory cumlsAfter = perp.cumulatives();
        assertEq(cumlsBefore.fundingX96, cumlsAfter.fundingX96);
        assertEq(cumlsBefore.longUtilPaymentsX96, cumlsAfter.longUtilPaymentsX96);
        assertEq(perp.rates().lastTouch, ratesBefore.lastTouch);
        assertEq(position(perp, posIds.maker1).margin, posBefore.margin);
    }

    function test_previewPosition_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.previewPosition(posIds.taker2 + 1);
    }

    function test_previewPosition_PayableLiqFeeIsCappedAtEquity() public {
        PositionPreview memory healthy = perp.previewPosition(posIds.taker1);
        assertGt(healthy.nominalLiqFee, 0);
        assertEq(healthy.payableLiqFee, healthy.nominalLiqFee, "healthy: payable == nominal");
        assertFalse(healthy.liquidatable);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);

        PositionPreview memory underwater = perp.previewPosition(posIds.taker1);
        assertTrue(underwater.liquidatable);
        assertLt(underwater.equity, 0);
        assertGt(underwater.nominalLiqFee, 0);
        assertEq(underwater.payableLiqFee, 0, "underwater: payable is 0");
    }

    uint256 internal valuationNonce;

    function testFuzz_previewPosition_MakerValueCoversNetExposure(
        uint16 lowerSeed,
        uint16 widthSeed,
        uint64 liquiditySeed,
        int64[3] memory trades,
        uint16 removeBps
    ) public {
        createValuationMarket();
        int24 tickLower = int24(int256(uint256(bound(lowerSeed, 0, 200)))) * 30 + 36000;
        int24 tickUpper = tickLower + int24(int256(uint256(bound(widthSeed, 1, 100)))) * 30;
        uint128 liquidity = uint128(bound(liquiditySeed, 1e7, 2e9));
        uint256 posId = openValuationMaker(tickLower, tickUpper, liquidity, 50_000e6);
        for (uint256 i; i < 3; ++i) {
            int256 perpDelta = bound(int256(trades[i]), -20e6, 20e6);
            if (perpDelta != 0) tryValuationTaker(perpDelta);
        }
        uint128 removed = uint128(uint256(liquidity) * bound(removeBps, 0, 9_000) / 10_000);
        if (removed != 0) {
            vm.prank(perp.positionOwner(posId));
            perp.adjustMaker(AdjustMakerParams(posId, 0, -int128(removed), 0, 0, EXPIRE_AFTER));
        }
        assertValuationBounds(posId);
    }

    function test_previewPosition_ResidualShortValuedAtPerpDebt() public {
        createValuationMarket();
        uint256 posId = openValuationMaker(39300, 39600, 300e6, 50_000e6);
        for (uint256 i; i < 6; ++i) {
            tryValuationTaker(3e6);
        }
        vm.warp(block.timestamp + 2 hours);
        perp.touch();
        (int24 tick,,,) = perp.poolState();
        assertGe(tick, 39600, "price passed through the range");
        // Price above the range: the range holds only USD, so net exposure equals the perp debt.
        (uint256 netNotional, uint256 liquidityValue) = assertValuationBounds(posId);
        assertGt(netNotional, liquidityValue, "perp debt dominates the USD inventory");
        assertEq(perp.previewPosition(posId).value, netNotional);
    }

    function test_previewPosition_NetLongValuedAtInventoryNotional() public {
        createValuationMarket();
        uint256 posId = openValuationMaker(38400, 38700, 300e6, 50_000e6);
        for (uint256 i; i < 6; ++i) {
            tryValuationTaker(-3e6);
        }
        (int24 tick,,,) = perp.poolState();
        assertLt(tick, 38400, "price fell through the range");
        (uint256 netNotional, uint256 liquidityValue) = assertValuationBounds(posId);
        assertEq(netNotional, liquidityValue);
        assertEq(perp.previewPosition(posId).value, netNotional);
    }

    function assertValuationBounds(uint256 posId) internal view returns (uint256 netNotional, uint256 liquidityValue) {
        PositionPreview memory preview = perp.previewPosition(posId);
        Maker memory maker = makerDetails(perp, posId);
        Position memory pos = position(perp, posId);
        (, uint160 sqrtPrice,,) = perp.poolState();
        (uint256 perps, uint256 usd) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(maker.tickLower),
            TickMath.getSqrtPriceAtTick(maker.tickUpper),
            maker.liquidity
        );
        int256 netExposure = int256(pos.delta.amount0()) + int256(perps);
        netNotional = uint256(netExposure < 0 ? -netExposure : netExposure).fullMulDiv(preview.markPrice, Q96);
        liquidityValue = perps.fullMulDiv(preview.markPrice, Q96) + usd;
        assertGe(preview.value + 1, netNotional, "value understates net exposure");
        int256 expectedPnl =
            netExposure * int256(preview.markPrice) / int256(Q96) + int256(pos.delta.amount1()) + int256(usd);
        assertApproxEqAbs(preview.unrealizedPnl, expectedPnl, 2, "pnl must equal net exposure at mark plus net cash");
    }

    function createValuationMarket() internal {
        Modules memory m = modules;
        m.priceImpact = new WidePriceImpact();
        perp = createPerp(m);
        openValuationMaker(33000, 45000, 3e9, 100_000e6);
    }

    function openValuationMaker(int24 tickLower, int24 tickUpper, uint128 liquidity, uint128 margin)
        internal
        returns (uint256 posId)
    {
        address holder = address(uint160(0xA0A0000 + ++valuationNonce));
        vm.prank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = openMaker(
            OpenMakerParams(holder, margin, tickLower, tickUpper, liquidity, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
    }

    function tryValuationTaker(int256 perpDelta) internal {
        address holder = address(uint160(0xB0B0000 + ++valuationNonce));
        deal(USDC, holder, 10_000e6);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), 10_000e6);
        try perp.openTaker(
            OpenTakerParams(
                holder, 10_000e6, perpDelta, perpDelta > 0 ? type(uint256).max : 0, type(uint256).max, EXPIRE_AFTER
            )
        ) {}
            catch {}
        vm.stopPrank();
    }
}
