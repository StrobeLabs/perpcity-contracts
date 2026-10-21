// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "src/Perp.sol";

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {FlatFees, FlatMarginRatios, SettableMarginRatios} from "test/utils/PerpTestModules.sol";

import {LiquidationTestBase, AmmPricing} from "test/utils/LiquidationTestBase.sol";

/// @dev Composed scenarios backing the parameter examples in TRUST_ASSUMPTIONS.md.
contract LiquidationScenariosTest is LiquidationTestBase {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    // Happy paths

    function test_liquidateTaker_ThinLiqRatioBooksBadDebtFromCloseFees() public {
        Modules memory thinModules = modules;
        thinModules.fees = new FlatFees(0.0001e6, 0.001e6, 0.02e6, 0.01e18, 0.01e18, 0.001e6);
        thinModules.marginRatios = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.005e6, 0.002e6);
        // mark at the AMM price so the eligibility gate and the realized close price agree; equity
        // is drained by funding, isolating the close-fee band from mark/AMM divergence
        thinModules.pricing = new AmmPricing();
        Perp thinPerp = createPerp(thinModules);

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
        uint8[5][6] memory expected = [
            [uint8(1), 1, 1, 1, 3],
            [uint8(0), 0, 0, 2, 3],
            [uint8(0), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3]
        ];
        for (uint256 h; h < 6; ++h) {
            uint256 snapshot = vm.snapshotState();
            (uint256 victim, uint256 size) = openThinBookVictim(healths[h], modules.marginRatios);
            assertLiquidationRow(victim, size, expected[h]);
            if (healths[h] == 25000) {
                assertLiquidationOutcome(victim, size, LIQ_PRICE_IMPACT);
                assertLiquidationOutcome(victim, size * 90 / 100, LIQ_PRICE_IMPACT);
                assertBackstopOutcome(victim, LIQ_NOT_LIQUIDATABLE);
            }
            vm.revertToState(snapshot);
        }
    }

    function test_liquidateTaker_BackstopAboveClosingCostLeavesNoGap() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.1e6, 0.06e6, 0.04e6);
        uint256[7] memory healths = [uint256(65_000), 55_000, 45_000, 35_000, 32_000, 30_000, 25_000];
        uint8[5][7] memory expected = [
            [uint8(1), 1, 1, 1, 3],
            [uint8(0), 0, 0, 2, 3],
            [uint8(0), 0, 0, 2, 3],
            [uint8(0), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3]
        ];
        uint8[7] memory expectedBackstop = [uint8(1), 1, 1, 0, 0, 0, 0];
        for (uint256 h; h < 7; ++h) {
            uint256 snapshot = vm.snapshotState();
            (uint256 victim, uint256 size) = openThinBookVictim(healths[h], ratios);
            assertLiquidationRow(victim, size, expected[h]);
            assertBackstopOutcome(victim, expectedBackstop[h]);
            vm.revertToState(snapshot);
        }
    }

    function test_liquidateTaker_MarkDragLiquidatesMaxLeverageShortWithoutArbitrage_WideBand() public {
        (uint256 minutesToLiquidatable, int256 draggerPnl) = dragMarkUntilLiquidatable(0.1e18, 0.09e18);
        assertLe(minutesToLiquidatable, 5);
        assertEq(draggerPnl, 27_026_644, "dragging the mark pays without arbitrage");
    }

    function test_liquidateTaker_MarkDragLiquidatesMaxLeverageShortWithoutArbitrage_NarrowBand() public {
        (uint256 minutesToLiquidatable, int256 draggerPnl) = dragMarkUntilLiquidatable(0.02e18, 0.012e18);
        assertGt(minutesToLiquidatable, 5, "a narrow band slows the drag");
        assertLe(minutesToLiquidatable, 30);
        assertEq(draggerPnl, 4_392_317, "dragging the mark pays without arbitrage");
    }

    function test_issue363_AdverseEdgeCloseCostsAtMostTheReserve() public {
        uint256 victimId = _issue363OpenLongAtHealth(0.04e6);
        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        PositionPreview memory preview = perp.previewPosition(victimId);
        (uint256 sqrtMin,) = perp.modules().priceImpact.sqrtPriceBounds(0, 0, 0, 0, preview.markPrice);
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtStart = _sqrtStartForSell(uint160(sqrtMin), sqrtPrice, liquidity, size);
        _issue363MovePoolToward(sqrtStart);

        preview = perp.previewPosition(victimId);
        uint256 reserve = _issue363CloseReserve(preview.markPrice, size, preview.value, true);
        address owner = perp.positionOwner(victimId);
        uint256 ownerBefore = USDC.balanceOf(owner);
        uint256 liqBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        int256 equityBefore = preview.equity;
        assertGt(equityBefore, 0, "close starts with mark equity");

        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, uint128(size));

        (, uint160 sqrtEnd,,) = perp.poolState();
        assertLt(uint256(sqrtEnd), uint256(sqrtStart), "sell walked down");
        if (sqrtEnd > uint160(sqrtMin)) {
            assertLt((uint256(sqrtEnd) - sqrtMin) * 1e6 / sqrtMin, 1000, "finished near the adverse edge");
        }
        uint256 received =
            (USDC.balanceOf(owner) - ownerBefore) + (USDC.balanceOf(users.liquidationFeeRecipient) - liqBefore);
        assertLt(received, uint256(equityBefore), "the close consumed equity");
        uint256 cost = uint256(equityBefore) - received;
        assertLe(cost, reserve, "adverse fill stays inside the close reserve");
    }
}
