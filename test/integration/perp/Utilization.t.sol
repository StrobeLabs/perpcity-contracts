// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { MIN_OPENING_MARGIN, MIN_TICK, POOL_MANAGER, TICK_SPACING, USDC } from "src/libraries/Constants.sol";
import { Capacity, Modules, PositionPreview, SolvencyState } from "src/libraries/Structs.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";

import { Base } from "../../Base.sol";

/// @dev Utilization behavior on the default market, or on one created from the default modules with production fees
/// or band, where swap fees, funding and the protocol fee are all live.
contract UtilizationDefaultPerpTest is Base {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    /// @dev Maker margin well above what the ranges below need.
    uint128 internal constant FUNDED_MAKER_MARGIN = 400e6;
    /// @dev Taker margin well above what the sizes below need.
    uint128 internal constant FUNDED_TAKER_MARGIN = 50e6;
    /// @dev USD the far-below range holds.
    uint256 internal constant FAR_BELOW_AMOUNT1 = 5e6;

    // Happy paths

    function test_adjustMaker_OutOfBandLiquidityLetsInBandMakerWithdraw() public {
        Modules memory m = modules;
        m.fees = deployProductionFees();
        perp = createPerp(m);
        uint256 inBand = openMaker(
            makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY)
        );
        openMaker(makerParams(users.maker2, FUNDED_MAKER_MARGIN, MAKER_1_TICK_UPPER, 40_080, MAKER_1_LIQUIDITY));
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));

        _openFarBelowRange();
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(inBand, 0, -int128(MAKER_1_LIQUIDITY)));
        assertEq(perp.capacity().long, 0);
    }

    function test_touch_RewardsConserveTakerPaymentsAndMatchPreview() public {
        uint256[4] memory makers = [
            openMaker(
                makerParams(
                    users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY
                )
            ),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, 200e6)),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_UPPER, MAKER_2_TICK_UPPER, 200e6)),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, 45_000, 45_600, 50e6))
        ];
        uint256[2] memory takers = [
            openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6)),
            openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.2e6))
        ];

        uint256 timestamp = block.timestamp;
        uint256 credited;
        uint256 paid;
        uint256 reserved;
        for (uint256 step; step < 4; ++step) {
            uint256[4] memory before;
            for (uint256 i; i < 4; ++i) {
                before[i] = perp.previewPosition(makers[i]).pendingLpFees;
            }
            (uint256 paidBefore, uint256 reservedBefore) = _takerUtil(takers);
            timestamp += 3 hours;
            vm.warp(timestamp);
            uint256[4] memory previewed;
            for (uint256 i; i < 4; ++i) {
                previewed[i] = perp.previewPosition(makers[i]).pendingLpFees;
            }
            perp.touch();
            for (uint256 i; i < 4; ++i) {
                uint256 accrued = perp.previewPosition(makers[i]).pendingLpFees;
                assertEq(accrued, previewed[i], "preview must equal accrued");
                credited += accrued - before[i];
            }
            (uint256 paidAfter, uint256 reservedAfter) = _takerUtil(takers);
            paid += paidAfter - paidBefore;
            reserved += reservedAfter - reservedBefore;
        }
        assertEq(perp.previewPosition(makers[3]).pendingLpFees, 0, "out-of-band range earns nothing");
        assertGt(credited, 0);
        assertLe(credited, paid - reserved, "makers credited more than takers paid");
        assertLe(paid - reserved - credited, 50, "reward leakage beyond rounding");
    }

    function test_previewPosition_RewardsMatchAccrualAcrossSwapsAndSettlement() public {
        uint256[3] memory makers = [
            openMaker(
                makerParams(
                    users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY
                )
            ),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, 200e6)),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_UPPER, MAKER_2_TICK_UPPER, 200e6))
        ];
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));
        openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.2e6));

        uint256 timestamp = block.timestamp;
        for (uint256 step; step < 6; ++step) {
            timestamp += 2 hours;
            vm.warp(timestamp);
            if (step % 2 == 1) {
                int256 perpDelta = step == 3 ? int256(-0.25e6) : int256(0.15e6);
                openTaker(takerParams(perpDelta > 0 ? users.taker1 : users.taker2, FUNDED_TAKER_MARGIN, perpDelta));
                timestamp += 1 hours;
                vm.warp(timestamp);
            }
            uint256[3] memory previewed;
            for (uint256 i; i < 3; ++i) {
                previewed[i] = perp.previewPosition(makers[i]).pendingLpFees;
            }
            perp.touch();
            for (uint256 i; i < 3; ++i) {
                assertEq(perp.previewPosition(makers[i]).pendingLpFees, previewed[i], "preview must equal accrued");
            }
        }
        for (uint256 i; i < 3; ++i) {
            PositionPreview memory preview = perp.previewPosition(makers[i]);
            assertGt(preview.pendingLpFees, 0, "in-band maker earned");
            vm.prank(users.maker1);
            perp.adjustMaker(makerMarginParams(makers[i], 0));
            assertEq(int256(uint256(perp.positions(makers[i]).margin)), preview.settledMargin, "settles the preview");
        }
    }

    function test_touch_IndexMoveBeyondBandZeroesBothSides() public {
        Modules memory m = modules;
        m.priceImpact = new PriceImpact(users.owner, PRODUCTION_PRICE_IMPACT_BOUND);
        m.fees = deployProductionFees();
        perp = createPerp(m);
        openMaker(
            makerParams(
                users.maker1, 10 * FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 10 * MAKER_1_LIQUIDITY
            )
        );
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));
        openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.3e6));

        updateBeacon(INITIAL_INDEX * 1015 / 1000);
        perp.touch();
        assertGt(perp.capacity().long, 0);
        assertGt(perp.capacity().short, 0);
        updateBeacon(INITIAL_INDEX * 1025 / 1000);
        perp.touch();
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
    }

    function test_openMaker_CapacityIgnoresCheapFarBelowRange() public {
        Modules memory m = modules;
        m.fees = deployProductionFees();
        perp = createPerp(m);
        uint256 near = openMaker(
            makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY)
        );
        uint256 taker = openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.7e6));
        uint128 capacityBefore = perp.capacity().short;
        uint64 feeBefore = perp.rates().shortUtilFeePerDay;
        (uint128 longCloseBefore,) = perp.physicalCloseCapacity();

        uint256 attacker = _openFarBelowRange();
        assertEq(perp.capacity().short, capacityBefore);
        assertEq(perp.rates().shortUtilFeePerDay, feeBefore);
        (uint128 longCloseAfter,) = perp.physicalCloseCapacity();
        assertGt(longCloseAfter - longCloseBefore, 1e12, "physical close capacity still counts it");

        uint256 nearBefore = perp.previewPosition(near).pendingLpFees;
        vm.warp(block.timestamp + 1 days);
        perp.touch();
        assertApproxEqAbs(
            perp.previewPosition(near).pendingLpFees - nearBefore, perp.previewPosition(taker).pendingUtil, 1
        );
        assertEq(perp.previewPosition(attacker).pendingLpFees, 0);
    }

    function test_touch_GasBoundedByTicksInBand() public {
        openMaker(makerParams(users.maker2, 10 * FUNDED_MAKER_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, 2000e6));
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));
        openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.3e6));
        for (uint256 i; i < 64; ++i) {
            int24 tickLower = int24(38_100) + int24(int256(i)) * TICK_SPACING;
            if (tickLower >= 39_090 && tickLower < 39_150) continue;
            openMaker(makerParams(users.maker1, uint128(MIN_OPENING_MARGIN), tickLower, tickLower + TICK_SPACING, 1e6));
        }
        vm.warp(block.timestamp + 1 hours);
        uint256 first = _coldTouchGas();
        uint256 sameBlock = _coldTouchGas();
        assertLt(sameBlock, first, "same-block touch skips reward distribution");
        assertLt(first, 3_000_000);
        assertLt(sameBlock, 1_000_000);
    }

    function test_adjustTaker_WithdrawalSettlesReserveAndSocializesPayout() public {
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        SolvencyState memory solvencyBefore = perp.solvencyState();
        assertGt(solvencyBefore.badDebt, 0);
        uint256 holderBalanceBefore = USDC.balanceOf(users.taker2);
        uint256 reserve = perp.previewPosition(posIds.taker2).pendingReserveUtil;
        assertGt(reserve, 0, "exercise reserve settlement before the payout");

        // taker2 is short and in profit after the crash; withdrawing margin routes a
        // socialized payout through transferMargin while bad debt is outstanding
        uint128 withdrawal = 1e6;
        vm.prank(users.taker2);
        perp.adjustTaker(takerMarginParams(posIds.taker2, -int128(withdrawal)));

        SolvencyState memory solvencyAfter = perp.solvencyState();
        uint256 received = USDC.balanceOf(users.taker2) - holderBalanceBefore;

        assertLt(received, withdrawal, "withdrawal was haircut");
        uint256 reserveRepay = reserve.min(solvencyBefore.badDebt);
        assertEq(
            solvencyBefore.badDebt - solvencyAfter.badDebt,
            withdrawal - received + reserveRepay,
            "reserve settlement and haircut extinguished bad debt"
        );
        assertEq(
            solvencyBefore.totalMargin - solvencyAfter.totalMargin,
            received + reserve - reserveRepay,
            "margin debited only by payouts and finalized reserve"
        );
    }

    // Helpers

    /// @dev Opens, as the attacker, a cheap range at the bottom of the tick space: it adds long-close depth but sits
    /// far outside any utilization band.
    function _openFarBelowRange() internal returns (uint256) {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(MIN_TICK);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(MIN_TICK + TICK_SPACING);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtUpper, FAR_BELOW_AMOUNT1);
        return openMaker(
            makerParams(users.attacker, uint128(MIN_OPENING_MARGIN), MIN_TICK, MIN_TICK + TICK_SPACING, liquidity)
        );
    }

    function _takerUtil(uint256[2] memory takers) internal view returns (uint256 paid, uint256 reserved) {
        for (uint256 i; i < 2; ++i) {
            PositionPreview memory preview = perp.previewPosition(takers[i]);
            paid += preview.pendingUtil;
            reserved += preview.pendingReserveUtil;
        }
    }

    function _coldTouchGas() internal returns (uint256 used) {
        vm.cool(address(perp));
        vm.cool(address(POOL_MANAGER));
        uint256 start = gasleft();
        perp.touch();
        used = start - gasleft();
    }
}
