// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IMarginRatios } from "src/interfaces/modules/IMarginRatios.sol";
import { E6, Q96, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { Modules, Position } from "src/libraries/Structs.sol";
import { Base } from "test/Base.sol";
import { FlatFees } from "./../../mocks/Fees.sol";
import { FlatMarginRatios, SettableMarginRatios } from "./../../mocks/MarginRatios.sol";
import { AmmPricing } from "./../../mocks/Pricing.sol";

/// @dev The result of a liquidation or backstop attempt in the outcome matrices.
enum Outcome {
    Ok,
    NotLiquidatable,
    HealthNotImproved,
    PriceImpactTooHigh
}

/// @dev Composed scenarios backing the parameter examples in TRUST_ASSUMPTIONS.md.
contract LiquidationScenariosTest is Base {
    using FixedPointMathLib for *;
    using SafeTransferLib for address;

    // short names that keep each outcome matrix row on one line
    Outcome internal constant OK = Outcome.Ok;
    Outcome internal constant NOT_LIQUIDATABLE = Outcome.NotLiquidatable;
    Outcome internal constant NOT_IMPROVED = Outcome.HealthNotImproved;
    Outcome internal constant PRICE_IMPACT = Outcome.PriceImpactTooHigh;

    // a 2% LP fee that makes forced closes costly
    uint24 internal constant CLOSE_LP_FEE = 0.02e6;

    // thin taker buffer of the close-fee scenario: 0.5% liquidation and 0.2% backstop ratios, 0.1% liquidation fee
    uint24 internal constant THIN_TAKER_LIQ_RATIO = 0.005e6;
    uint24 internal constant THIN_TAKER_BACKSTOP_RATIO = 0.002e6;
    uint24 internal constant THIN_LIQ_FEE = 0.001e6;

    // wide range of the thin and drag books
    int24 internal constant WIDE_TICK_LOWER = 33_000;
    int24 internal constant WIDE_TICK_UPPER = 45_000;

    // Happy paths

    function test_liquidateTaker_ThinLiqRatioBooksBadDebtFromCloseFees() public {
        Modules memory thinModules = modules;
        thinModules.fees = new FlatFees(C_FEE, INS_FEE, CLOSE_LP_FEE, 0.01e18, 0.01e18, THIN_LIQ_FEE);
        thinModules.marginRatios = new FlatMarginRatios(
            MAKER_INIT_RATIO,
            MAKER_LIQ_RATIO,
            MAKER_BACKSTOP_RATIO,
            TAKER_INIT_RATIO,
            THIN_TAKER_LIQ_RATIO,
            THIN_TAKER_BACKSTOP_RATIO
        );
        // mark at the AMM price so the eligibility gate and the realized close price agree; equity
        // is drained by funding, isolating the close-fee band from mark/AMM divergence
        thinModules.pricing = new AmmPricing();
        vm.label(address(thinModules.fees), "ThinFees");
        vm.label(address(thinModules.marginRatios), "ThinMarginRatios");
        vm.label(address(thinModules.pricing), "AmmPricing");
        IPerp thinPerp = createPerp(thinModules);

        openMaker(thinPerp, maker1Params());
        openMaker(thinPerp, maker2Params());
        uint256 posId = openTaker(thinPerp, taker1Params());

        uint256 ownerBalanceBefore = USDC.balanceOf(users.taker1);
        uint128 perpAmount = fullTakerAmount(thinPerp, posId);

        // cache a funding rate that drains the long taker's margin over time
        updateBeacon(INITIAL_INDEX / 2);
        thinPerp.touch();
        skip(1 hours);
        thinPerp.touch();

        // the gate holds through 131 ten-minute steps of drain (not deep insolvency) and first passes at the
        // next one, where pre-close equity is just under it
        skip(131 * 10 minutes);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        thinPerp.liquidateTaker(posId, users.liquidationFeeRecipient, perpAmount);

        skip(10 minutes);
        vm.prank(users.liquidator);
        thinPerp.liquidateTaker(posId, users.liquidationFeeRecipient, perpAmount);

        // the gate passed with positive fee-exclusive equity, yet mandatory close swap fees pushed
        // realized equity negative: bad debt is booked and the owner receives nothing
        assertEq(thinPerp.solvencyState().badDebt, 410_145, "close fees realized bad debt at the boundary");
        assertEq(USDC.balanceOf(users.taker1), ownerBalanceBefore, "no equity payout to the owner");
    }

    function test_liquidateTaker_PartialAvailabilityByHealthAndSize() public {
        uint256[6] memory healths = [uint256(55_000), 45_000, 35_000, 32_000, 30_000, 25_000];
        // rows: the healths above; columns: liquidating 1%, 5%, 10%, 25% and 50% of the position
        Outcome[5][6] memory expected = [
            [NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, PRICE_IMPACT],
            [OK, OK, OK, NOT_IMPROVED, PRICE_IMPACT],
            [OK, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT],
            [NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT],
            [NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT],
            [NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT]
        ];
        for (uint256 h; h < 6; ++h) {
            uint256 snapshot = vm.snapshotState();
            (uint256 victim, uint256 size) = _openThinBookVictim(healths[h], modules.marginRatios);
            _assertLiquidationRow(victim, size, expected[h]);
            if (healths[h] == 25_000) {
                _assertLiquidationOutcome(victim, size, PRICE_IMPACT);
                _assertLiquidationOutcome(victim, size * 90 / 100, PRICE_IMPACT);
                _assertBackstopOutcome(victim, NOT_LIQUIDATABLE);
            }
            vm.revertToState(snapshot);
        }
    }

    function test_liquidateTaker_BackstopAboveClosingCostLeavesNoGap() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        vm.label(address(ratios), "SettableMarginRatios");
        ratios.setTakerMarginRatios(TAKER_INIT_RATIO, 0.06e6, 0.04e6);
        uint256[7] memory healths = [uint256(65_000), 55_000, 45_000, 35_000, 32_000, 30_000, 25_000];
        // rows: the healths above; columns: liquidating 1%, 5%, 10%, 25% and 50% of the position
        Outcome[5][7] memory expected = [
            [NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, PRICE_IMPACT],
            [OK, OK, OK, NOT_IMPROVED, PRICE_IMPACT],
            [OK, OK, OK, NOT_IMPROVED, PRICE_IMPACT],
            [OK, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT],
            [NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT],
            [NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT],
            [NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, NOT_IMPROVED, PRICE_IMPACT]
        ];
        Outcome[7] memory expectedBackstop = [NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, NOT_LIQUIDATABLE, OK, OK, OK, OK];
        for (uint256 h; h < 7; ++h) {
            uint256 snapshot = vm.snapshotState();
            (uint256 victim, uint256 size) = _openThinBookVictim(healths[h], ratios);
            _assertLiquidationRow(victim, size, expected[h]);
            _assertBackstopOutcome(victim, expectedBackstop[h]);
            vm.revertToState(snapshot);
        }
    }

    function test_liquidateTaker_MarkDragLiquidatesMaxLeverageShortWithoutArbitrage_WideBand() public {
        (uint256 minutesToLiquidatable, int256 draggerPnl) = _dragMarkUntilLiquidatable(PRICE_IMPACT_BOUND, 0.09e18);
        assertLe(minutesToLiquidatable, 5);
        assertEq(draggerPnl, 27_026_644, "dragging the mark pays without arbitrage");
    }

    function test_liquidateTaker_MarkDragLiquidatesMaxLeverageShortWithoutArbitrage_NarrowBand() public {
        (uint256 minutesToLiquidatable, int256 draggerPnl) =
            _dragMarkUntilLiquidatable(PRODUCTION_PRICE_IMPACT_BOUND, 0.012e18);
        assertGt(minutesToLiquidatable, 5, "a narrow band slows the drag");
        assertLe(minutesToLiquidatable, 30);
        assertEq(draggerPnl, 4_392_317, "dragging the mark pays without arbitrage");
    }

    // Helpers

    /// @dev Liquidates 1%, 5%, 10%, 25% and 50% of the victim, each from the same state, expecting `expected`.
    function _assertLiquidationRow(uint256 victim, uint256 size, Outcome[5] memory expected) internal {
        uint256[5] memory pcts = [uint256(1), 5, 10, 25, 50];
        for (uint256 i; i < 5; ++i) {
            _assertLiquidationOutcome(victim, size * pcts[i] / 100, expected[i]);
        }
    }

    function _assertLiquidationOutcome(uint256 victim, uint256 amount, Outcome outcome) internal {
        uint256 snapshot = vm.snapshotState();
        Position memory before = perp.positions(victim);
        address ownerBefore = perp.positionOwner(victim);
        _expectOutcome(outcome);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victim, users.liquidationFeeRecipient, uint128(amount));
        if (outcome == OK) {
            assertEq(perp.positions(victim).delta.amount0(), before.delta.amount0() - int128(int256(amount)));
            assertEq(
                perp.positionOwner(victim),
                amount == uint256(uint128(before.delta.amount0())) ? address(0) : ownerBefore
            );
        }
        vm.revertToState(snapshot);
    }

    function _assertBackstopOutcome(uint256 victim, Outcome outcome) internal {
        uint256 snapshot = vm.snapshotState();
        _expectOutcome(outcome);
        vm.prank(users.backstopper);
        perp.backstopTaker(victim, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        if (outcome == OK) assertEq(perp.positionOwner(victim), users.positionRecipient);
        vm.revertToState(snapshot);
    }

    function _expectOutcome(Outcome outcome) internal {
        if (outcome == NOT_LIQUIDATABLE) vm.expectRevert(Errors.NotLiquidatable.selector);
        else if (outcome == NOT_IMPROVED) vm.expectRevert(Errors.HealthNotImproved.selector);
        else if (outcome == PRICE_IMPACT) vm.expectRevert(Errors.PriceImpactTooHigh.selector);
    }

    /// @dev Replaces the default market with one on `ratios` whose only depth is a thin wide maker2 range. A 1-perp
    /// taker1 long buys from a deep maker1 range that then exits, and a taker2 sale moves the pool to where the long's
    /// health is `healthE6`; the index follows the AMM price.
    function _openThinBookVictim(
        uint256 healthE6,
        IMarginRatios ratios
    )
        internal
        returns (uint256 victim, uint256 size)
    {
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.fees = new FlatFees(C_FEE, INS_FEE, CLOSE_LP_FEE, 0, 0, LIQ_FEE);
        vm.label(address(m.fees), "ThinBookFees");
        perp = createPerp(m);
        openMaker(makerParams(users.maker2, 1000e6, WIDE_TICK_LOWER, WIDE_TICK_UPPER, 5e7));
        uint128 deepLiquidity = 5e9;
        uint256 deep =
            openMaker(makerParams(users.maker1, 3000e6, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, deepLiquidity));
        victim = openTaker(takerParams(users.taker1, 6.5e6, 1e6, type(uint256).max));

        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(deep, 0, -int128(deepLiquidity)));

        Position memory pos = perp.positions(victim);
        size = uint256(int256(pos.delta.amount0()));
        int256 cash = int256(uint256(pos.margin)) + pos.delta.amount1();
        uint256 targetMark = uint256(-cash).fullMulDiv(Q96 * E6, size * (E6 - healthE6));
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtTarget = uint160(targetMark.mulSqrt(Q96));
        int256 saleSize = -int256(SqrtPriceMath.getAmount0Delta(sqrtTarget, sqrtPrice, liquidity, true));
        openTaker(takerParams(users.taker2, 100e6, saleSize, type(uint256).max));
        (,, uint256 ammPrice,) = perp.poolState();
        updateBeacon(ammPrice);
    }

    /// @dev Replaces the default market with a production-module one at `priceImpactBound` and opens a 10-perp taker2
    /// short. Each minute the attacker buys the pool `pushAboveMark` above the mark until the short is liquidatable,
    /// liquidates it, then unwinds one push a minute. Returns the minutes the drag took and the attacker's PnL.
    function _dragMarkUntilLiquidatable(
        uint256 priceImpactBound,
        uint256 pushAboveMark
    )
        internal
        returns (uint256 minutesToLiquidatable, int256 draggerPnl)
    {
        {
            (Modules memory m,) = productionModules(MAX_PREMIUM_RATIO, priceImpactBound);
            perp = createPerp(m);
        }
        openMaker(makerParams(users.maker1, 1_000_000e6, WIDE_TICK_LOWER, WIDE_TICK_UPPER, 30e9));
        uint256 victim = openTaker(takerParams(users.taker2, 55e6, -10e6, type(uint256).max));

        uint256 startBalance = USDC.balanceOf(users.attacker);
        uint256[] memory pushes = new uint256[](60);
        uint256 pushCount;
        uint256 timestamp = block.timestamp;
        for (uint256 i; i < 60; ++i) {
            if (perp.previewPosition(victim).liquidatable) {
                minutesToLiquidatable = i;
                break;
            }
            uint256 mark = perp.previewPosition(victim).markPrice;
            uint160 target = uint160(mark.mulWad(1e18 + pushAboveMark).mulSqrt(Q96));
            (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
            if (target > sqrtPrice) {
                uint256 perps = SqrtPriceMath.getAmount0Delta(sqrtPrice, target, liquidity, false);
                if (perps > 2) {
                    uint128 margin = uint128(perps.fullMulDiv(mark, Q96) / 5 + 10e6);
                    pushes[pushCount++] =
                        openTaker(takerParams(users.attacker, margin, int256(perps), type(uint256).max));
                }
            }
            timestamp += 1 minutes;
            vm.warp(timestamp);
            perp.touch();
        }
        assertGt(minutesToLiquidatable, 0, "victim became liquidatable");

        uint128 victimSize = fullTakerAmount(victim);
        vm.prank(users.attacker);
        perp.liquidateTaker(victim, users.attacker, victimSize);
        assertEq(perp.positionOwner(victim), address(0), "victim fully liquidated");

        // the dragger unwinds one push a minute, oldest first, each close inside the price-impact band
        for (uint256 i; i < pushCount; ++i) {
            int256 size = int256(uint256(fullTakerAmount(pushes[i])));
            vm.prank(users.attacker);
            perp.adjustTaker(adjustTakerParams(pushes[i], 0, -size, true));
            assertEq(perp.positionOwner(pushes[i]), address(0), "dragger closed the push");
            timestamp += 1 minutes;
            vm.warp(timestamp);
            perp.touch();
        }
        draggerPnl = int256(USDC.balanceOf(users.attacker)) - int256(startBalance);
    }
}
