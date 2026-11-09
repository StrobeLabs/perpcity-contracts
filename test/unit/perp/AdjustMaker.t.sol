// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { INT_Q96, MIN_OPENING_MARGIN, POOL_MANAGER, Q128, Q192, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    AdjustMakerParams,
    BalanceDelta,
    Capacity,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    Modules,
    OpenInterest,
    OpenMakerParams,
    OpenTakerParams,
    PhysicalCapacity,
    Position,
    PositionPreview,
    SolvencyState,
    Taker
} from "src/libraries/Structs.sol";
import { Pricing } from "src/modules/Pricing.sol";
import { Base } from "./../../Base.sol";
import { FlatFees } from "./../../mocks/Fees.sol";
import { SettableFunding } from "./../../mocks/Funding.sol";
import { FlatMarginRatios, SettableMarginRatios } from "./../../mocks/MarginRatios.sol";

contract AdjustMakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    struct LiquidityChangeExpected {
        Position position;
        Maker maker;
        FundingState funding;
        PhysicalCapacity physical;
        Capacity capacity;
        uint256 amount0;
        uint256 amount1;
        uint256 wallet;
        uint256 perpBalance;
        uint256 nextId;
    }

    struct ConversionExpected {
        Position position;
        Cumulatives cumulatives;
        OpenInterest oi;
        FundingState funding;
        SolvencyState solvency;
        FeeFund fees;
    }

    // live maker initial ratio (200%) above maker1's ~101% opening health
    uint24 internal constant RAISED_MAKER_INIT_RATIO = 2e6;

    // taker initial ratio (1000%) that maker1's conversion cannot meet, and a taker1 margin that meets it
    uint24 internal constant UNREACHABLE_TAKER_INIT_RATIO = 10e6;
    uint128 internal constant HIGH_RATIO_TAKER_MARGIN = 500e6;

    // second maker2 position at exactly MIN_OPENING_MARGIN with dust liquidity
    uint128 internal constant FLOOR_MAKER_LIQUIDITY = 3_000_000;

    // short that sells down through maker1's range, and the margin maker1 withdraws on its full exit
    uint128 internal constant DEEP_SHORT_MARGIN = 30e6;
    int256 internal constant DEEP_SHORT_SIZE = -2.2e6;
    int128 internal constant NEGATIVE_QUOTE_EXIT_WITHDRAWAL = 85e6;

    // margin of each maker in the rounding-dust exit; the exit withdraws all but MIN_OPENING_MARGIN
    uint128 internal constant DUST_EXIT_MARGIN = 400e6;
    int128 internal constant DUST_EXIT_WITHDRAWAL = int128(DUST_EXIT_MARGIN - MIN_OPENING_MARGIN);

    uint128 internal constant CLOSE_FUNDING_DEFICIT = 50e6;
    uint128 internal constant CLOSE_FUNDING_OWED = MAKER_1_MARGIN + CLOSE_FUNDING_DEFICIT;

    Position internal maker1PosBefore;
    Maker internal maker1DetailsBefore;

    uint128 internal totalMarginBefore;
    uint128 internal longCapBefore;
    uint128 internal shortCapBefore;

    function setUp() public override {
        super.setUp();
        openMaker1();
        maker1PosBefore = perp.positions(posIds.maker1);
        maker1DetailsBefore = perp.makerDetails(posIds.maker1);

        openMaker2();
        totalMarginBefore = perp.solvencyState().totalMargin;
        Capacity memory capBefore = perp.capacity();
        longCapBefore = capBefore.long;
        shortCapBefore = capBefore.short;
    }

    // Reverts

    function test_adjustMaker_Reverts_ZeroCapacity() public {
        // dust liquidity addition whose capacity increment floors to zero on both sides
        AdjustMakerParams memory adjustMaker1Params = adjustMakerParams(posIds.maker1, 0, 300);

        vm.expectRevert(Errors.ZeroCapacity.selector);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMaker1Params);
    }

    /// @dev Conversions re-enter the taker book, so they must meet the same opening floor as
    /// openTaker. Pre-fix, a maker whose settled margin was fee-eroded below MIN_OPENING_MARGIN
    /// could still convert on full removal, leaving sub-floor taker dust that consumes OI
    /// capacity while being uneconomic to liquidate or backstop.
    function test_adjustMaker_Reverts_ConvertToTaker_MarginTooLow() public {
        uint256 floorMakerId = _openErodedFloorMaker();

        AdjustMakerParams memory exitParams = adjustMakerParams(floorMakerId, 0, -FLOOR_MAKER_LIQUIDITY.toInt128());

        for (uint256 i; i < 2; ++i) {
            if (i != 0) perp.setPositionMargin(floorMakerId, 0);
            PositionPreview memory preview = perp.previewPosition(floorMakerId);
            assertLt(preview.settledMargin, MIN_OPENING_MARGIN.toInt256());
            if (i != 0) assertLt(preview.settledMargin, 0);

            vm.expectRevert(Errors.MarginTooLow.selector);
            vm.prank(users.maker2);
            perp.adjustMaker(exitParams);
        }
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenConversionBelowTakerInitial() public {
        Modules memory m = modules;
        m.marginRatios = new FlatMarginRatios(
            MAKER_INIT_RATIO,
            MAKER_LIQ_RATIO,
            MAKER_BACKSTOP_RATIO,
            UNREACHABLE_TAKER_INIT_RATIO,
            TAKER_LIQ_RATIO,
            TAKER_BACKSTOP_RATIO
        );
        IPerp conversionPerp = createPerp(m);

        uint256 makerPosId = openMaker(conversionPerp, maker1Params());
        openMaker(conversionPerp, maker2Params());

        OpenTakerParams memory params = taker1Params();
        params.margin = HIGH_RATIO_TAKER_MARGIN;
        openTaker(conversionPerp, params);

        AdjustMakerParams memory adjustMaker1Params = adjustMakerParams(makerPosId, 0, -MAKER_1_LIQUIDITY.toInt128());

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.maker1);
        conversionPerp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_NegativeSettledMargin() public {
        updateBeacon(INITIAL_INDEX * 3 / 2); // update beacon to higher index
        perp.touch();
        skip(1 days);

        // open a long to receive funding
        openTaker1();

        skip(2 weeks); // enough time to accrue more funding than the position's margin

        assertLt(perp.previewPosition(posIds.maker1).settledMargin, 0);
        AdjustMakerParams memory adjustMaker1Params = makerMarginParams(posIds.maker1, 0);

        // Funding insolvency must not become an unsigned collateral balance.
        vm.prank(users.maker1);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_DeadlineExpired() public {
        AdjustMakerParams memory params = makerMarginParams(posIds.maker1, 0);
        params.deadline = 0;
        expectRevert_DeadlineExpired(users.maker1, abi.encodeCall(perp.adjustMaker, (params)));
    }

    function test_adjustMaker_Reverts_PositionDoesNotExist() public {
        uint256 unassignedId = perp.nextPosId();
        expectRevert_PositionDoesNotExist(
            users.maker1, abi.encodeCall(perp.adjustMaker, (makerMarginParams(unassignedId, 0)))
        );
    }

    function test_adjustMaker_Reverts_UnauthorizedCaller() public {
        expectRevert_UnauthorizedCaller(abi.encodeCall(perp.adjustMaker, (makerMarginParams(posIds.maker1, 0))));
    }

    function test_adjustMaker_Reverts_NonMakerPosition() public {
        openTaker1();
        expectRevert_NonMakerPosition(
            users.taker1, abi.encodeCall(perp.adjustMaker, (makerMarginParams(posIds.taker1, 0)))
        );
    }

    // Valid owned maker: each token limit independently controls its side of a liquidity change.
    function test_adjustMaker_Reverts_MaxAmtExceeded() public {
        AdjustMakerParams memory adjustMaker1Params = adjustMakerParams(posIds.maker1, 0, 1);
        adjustMaker1Params.amt0Limit = 0;

        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_MinAmtUnmet() public {
        AdjustMakerParams memory adjustMaker1Params = adjustMakerParams(posIds.maker1, 0, -1);
        adjustMaker1Params.amt0Limit = type(uint256).max;

        vm.expectRevert(Errors.MinAmtUnmet.selector);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_MarginTooLow() public {
        AdjustMakerParams memory adjustMaker1Params =
            makerMarginParams(posIds.maker1, MIN_OPENING_MARGIN.toInt128() - MAKER_1_MARGIN.toInt128() - 1);

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMaker1Params);
    }

    // Full removal with no residual perps: the final signed equity decides close versus revert.
    function test_adjustMaker_Reverts_WhenFlatCloseEquityIsNegative() public {
        for (uint256 i; i < 2; ++i) {
            (uint256 posId, uint128 liquidity) = _flatMakerWithCloseEquity(-1, i != 0);
            Position memory position = perp.positions(posId);
            uint128 total = perp.solvencyState().totalMargin;
            uint256 wallet = USDC.balanceOf(users.maker1);

            vm.expectRevert(Errors.NegativeMargin.selector);
            vm.prank(users.maker1);
            perp.adjustMaker(adjustMakerParams(posId, 0, -int128(liquidity)));

            assertEq(perp.positions(posId), position);
            assertEq(perp.makerDetails(posId).liquidity, liquidity);
            assertEq(perp.positionOwner(posId), users.maker1);
            assertEq(perp.solvencyState().totalMargin, total);
            assertEq(USDC.balanceOf(users.maker1), wallet);
        }
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenAddingLiquidityBelowInitial() public {
        // maker1 opened at ~101% health; raising the live maker initial ratio above it makes any
        // liquidity addition (new exposure) fail the initial-ratio branch
        SettableMarginRatios settableRatios = installSettableMarginRatios();
        settableRatios.setMakerMarginRatios(RAISED_MAKER_INIT_RATIO, MAKER_LIQ_RATIO, MAKER_BACKSTOP_RATIO);

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 1e6, 1000));
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenWithdrawingWithLiquidityReductionBelowInitial() public {
        SettableMarginRatios settableRatios = installSettableMarginRatios();
        settableRatios.setMakerMarginRatios(RAISED_MAKER_INIT_RATIO, MAKER_LIQ_RATIO, MAKER_BACKSTOP_RATIO);

        // halving the liquidity while withdrawing is not a repair once the position is below the
        // live initial ratio
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, -20e6, -int128(MAKER_1_LIQUIDITY / 2)));
    }

    // Happy paths

    function test_adjustMaker_AddMargin() public {
        AdjustMakerParams memory params = makerMarginParams(posIds.maker1, 50e6);
        Position memory expected = maker1PosBefore;
        expected.margin += 50e6;
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        FundingState memory funding = perp.fundingState();
        PhysicalCapacity memory physical = perp.rawPhysicalCapacity();
        Capacity memory cap = perp.capacity();
        uint256 next = perp.nextPosId();

        // A margin-only adjustment leaves the pool position untouched.
        vm.expectCall(address(POOL_MANAGER), abi.encodeWithSelector(IPoolManager.unlock.selector), 0);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(50e6, totalMarginBefore + 50e6);
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(
            posIds.maker1,
            users.maker1,
            50e6,
            0,
            0,
            0,
            expected.delta,
            expected.margin,
            MAKER_1_LIQUIDITY,
            0,
            MakerFunding(0, 0)
        );
        vm.prank(users.maker1);
        perp.adjustMaker(params);

        assertEq(perp.positions(posIds.maker1), expected);
        assertEq(perp.makerDetails(posIds.maker1), maker1DetailsBefore);
        assertEq(perp.fundingState(), funding);
        assertEq(perp.rawPhysicalCapacity(), physical);
        assertEq(perp.capacity(), cap);
        assertEq(perp.openInterest(), OpenInterest(0, 0));
        assertEq(perp.feeFund(), FeeFund(0, 0, 0));
        assertEq(perp.solvencyState(), SolvencyState(0, totalMarginBefore + 50e6));
        assertEq(USDC.balanceOf(users.maker1), wallet - 50e6);
        assertEq(USDC.balanceOf(address(perp)), perpBalance + 50e6);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.nextPosId(), next);
    }

    function test_adjustMaker_RemoveMargin() public {
        Position memory expected = maker1PosBefore;
        expected.margin -= 1e6;
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        FundingState memory funding = perp.fundingState();
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-1e6, totalMarginBefore - 1e6);
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(
            posIds.maker1,
            users.maker1,
            -1e6,
            0,
            0,
            0,
            expected.delta,
            expected.margin,
            MAKER_1_LIQUIDITY,
            0,
            MakerFunding(0, 0)
        );
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, -1e6));

        assertEq(perp.positions(posIds.maker1), expected);
        assertEq(perp.makerDetails(posIds.maker1), maker1DetailsBefore);
        assertEq(perp.fundingState(), funding);
        assertEq(perp.solvencyState(), SolvencyState(0, totalMarginBefore - 1e6));
        assertEq(USDC.balanceOf(users.maker1), wallet + 1e6);
        assertEq(USDC.balanceOf(address(perp)), perpBalance - 1e6);
    }

    function test_adjustMaker_AddLiquidity() public {
        // The smallest tested admissible addition: 300 is rejected by ZeroCapacity above.
        _checkLiquidityAdjustment(400);
    }

    function test_adjustMaker_AddLiquiditySettlesElapsedUtilizationBeforeResize() public {
        Modules memory m = modules;
        m.funding = new SettableFunding();
        m.pricing = new Pricing(users.owner, 0);
        m.fees = new FlatFees(0, 0, 0, 0.1e18, 0.1e18, 0);
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        perp = createPerp(m);
        openMaker1();
        OpenMakerParams memory incumbent = maker1Params();
        incumbent.holder = users.maker2;
        uint256 incumbentId = openMaker(incumbent);
        openTaker1();

        uint256 initialEarnings = perp.previewPosition(incumbentId).pendingLpFees;
        uint256 initialResizedEarnings = perp.previewPosition(posIds.maker1).pendingLpFees;
        Capacity memory oldCapacity = perp.capacity();
        (int24 tick,,,) = perp.poolState();
        assertGt(tick, MAKER_1_TICK_LOWER);
        assertLt(tick, MAKER_1_TICK_UPPER);
        AdjustMakerParams memory params =
            adjustMakerParams(posIds.maker1, int128(MAKER_1_MARGIN), int128(MAKER_1_LIQUIDITY));

        skip(1 hours);
        assertGt(perp.previewPosition(incumbentId).pendingLpFees, initialEarnings);
        assertGt(perp.previewPosition(posIds.maker1).pendingLpFees, initialResizedEarnings);
        uint256 snapshot = vm.snapshotState();

        perp.touch();
        vm.prank(users.maker1);
        perp.adjustMaker(params);
        uint256 touchedEarnings = perp.previewPosition(incumbentId).pendingLpFees;
        Position memory touchedPosition = perp.positions(posIds.maker1);

        assertTrue(vm.revertToState(snapshot));
        vm.prank(users.maker1);
        perp.adjustMaker(params);
        assertEq(perp.makerDetails(posIds.maker1).liquidity, 2 * MAKER_1_LIQUIDITY);
        assertGt(perp.capacity().long, oldCapacity.long);
        assertGt(perp.capacity().short, oldCapacity.short);
        assertEq(perp.previewPosition(incumbentId).pendingLpFees, touchedEarnings, "incumbent elapsed earnings");
        assertEq(perp.positions(posIds.maker1), touchedPosition);
    }

    function test_adjustMaker_RemoveLiquidity() public {
        _checkLiquidityAdjustment(-1000);
    }

    /// @dev The same conversion rejects one atom below the settled floor and accepts the exact top-up.
    function test_adjustMaker_ConvertToTaker_MarginTopUpMeetsFloor() public {
        uint256 floorMakerId = _openErodedFloorMaker();
        PositionPreview memory pv = perp.previewPosition(floorMakerId);
        assertLt(pv.settledMargin, int256(uint256(MIN_OPENING_MARGIN)));
        int128 topUp = (int256(uint256(MIN_OPENING_MARGIN)) - pv.settledMargin).toInt128();
        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.maker2);
        perp.adjustMaker(adjustMakerParams(floorMakerId, topUp - 1, -FLOOR_MAKER_LIQUIDITY.toInt128()));
        uint256 wallet = USDC.balanceOf(users.maker2);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        uint128 total = perp.solvencyState().totalMargin;
        Maker memory maker = perp.makerDetails(floorMakerId);
        Position memory expected = perp.positions(floorMakerId);
        (, uint160 sqrtPrice,,) = perp.poolState();
        expected.delta =
            expected.delta + removeLiquidityDelta(maker.tickLower, maker.tickUpper, maker.liquidity, sqrtPrice);
        expected.margin = uint256(pv.settledMargin + topUp).toUint128();
        OpenInterest memory oi = perp.openInterest();
        if (expected.delta.amount0() < 0) oi.short += uint128(-expected.delta.amount0());
        else oi.long += uint128(expected.delta.amount0());
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(topUp, total + uint128(topUp));
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(oi);
        vm.expectEmit(address(perp));
        emit IPerp.MakerConverted(
            floorMakerId,
            users.maker2,
            topUp,
            -int128(maker.liquidity),
            pv.pendingFunding,
            pv.pendingLpFees,
            expected.delta,
            expected.margin,
            0,
            perp.cumulatives().fundingX96,
            MakerFunding(0, 0)
        );
        vm.prank(users.maker2);
        perp.adjustMaker(adjustMakerParams(floorMakerId, topUp, -FLOOR_MAKER_LIQUIDITY.toInt128()));

        Position memory converted = perp.positions(floorMakerId);
        Maker memory makerAfter = perp.makerDetails(floorMakerId);
        assertEq(makerAfter.liquidity, 0);
        assertNotEq(converted.delta.amount0(), 0);
        assertEq(converted.margin, expected.margin);
        assertEq(converted.margin, MIN_OPENING_MARGIN);
        assertEq(USDC.balanceOf(users.maker2), wallet - uint128(topUp));
        assertEq(USDC.balanceOf(address(perp)), perpBalance + uint128(topUp));
        assertEq(perp.solvencyState().totalMargin, total + uint128(topUp));
        assertEq(perp.positionOwner(floorMakerId), users.maker2);
    }

    function test_adjustMaker_ConvertToTaker() public {
        openTaker1();
        openTaker2();
        skip(1 minutes);
        perp.touch();
        PositionPreview memory pv = perp.previewPosition(posIds.maker1);
        ConversionExpected memory e;
        e.position = perp.positions(posIds.maker1);
        e.position.margin = uint256(pv.settledMargin).toUint128();
        e.position.lastCumlFundingX96 = perp.cumulatives().fundingX96;
        assertGt(pv.pendingLpFees + pv.pendingUtil, 0);
        e.cumulatives = perp.cumulatives();
        assertGt(e.cumulatives.shortUtilPaymentsX96, 0, "exercise a nonzero converted-side checkpoint");
        assertTrue(e.cumulatives.longUtilPaymentsX96 != e.cumulatives.shortUtilPaymentsX96, "distinguish the two sides");
        {
            (, uint160 sqrtPrice,,) = perp.poolState();
            uint160 upper = TickMath.getSqrtPriceAtTick(MAKER_1_TICK_UPPER);
            (uint256 amount0,) =
                principalAmounts(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY, sqrtPrice, false);
            e.position.delta = e.position.delta
                + removeLiquidityDelta(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY, sqrtPrice);
            assertLt(e.position.delta.amount0(), 0, "maker converts into the short book");
            e.oi = perp.openInterest();
            e.oi.short += uint128(-e.position.delta.amount0());
            e.funding = perp.fundingState();
            e.funding.baseX96 += int256(amount0) * INT_Q96;
            e.funding.inventoryX96 -= int256(uint256(MAKER_1_LIQUIDITY)) * int256(Q192 / sqrtPrice - Q192 / upper);
            e.funding.makerLiquidity -= MAKER_1_LIQUIDITY;
        }
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        uint256 next = perp.nextPosId();
        e.solvency = perp.solvencyState();
        e.fees = perp.feeFund();

        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(e.oi);
        vm.expectEmit(address(perp));
        emit IPerp.MakerConverted(
            posIds.maker1,
            users.maker1,
            0,
            -int128(MAKER_1_LIQUIDITY),
            pv.pendingFunding,
            pv.pendingLpFees + pv.pendingUtil,
            e.position.delta,
            e.position.margin,
            0,
            e.cumulatives.fundingX96,
            MakerFunding(0, 0)
        );
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -MAKER_1_LIQUIDITY.toInt128()));

        assertEq(perp.positions(posIds.maker1), e.position);
        Maker memory emptyMaker;
        assertEq(perp.makerDetails(posIds.maker1), emptyMaker);
        assertEq(
            perp.takerDetails(posIds.maker1),
            Taker(e.cumulatives.shortUtilPaymentsX96, e.cumulatives.shortReserveUtilPaymentsX96)
        );
        assertEq(perp.fundingState(), e.funding);
        assertEq(perp.openInterest(), e.oi);
        assertEq(perp.solvencyState(), e.solvency);
        assertEq(perp.feeFund(), e.fees);
        assertEq(USDC.balanceOf(users.maker1), wallet);
        assertEq(USDC.balanceOf(address(perp)), perpBalance);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.nextPosId(), next);
        assertEq(perp.capacity(), makerCapacity(perp, perp.makerDetails(posIds.maker2)));
        assertTakerSettled(perp, posIds.maker1);
    }

    /// @dev Exit-DoS regression: a full exit with a residual perp long can have negative cash
    /// equity (margin + amount1 < 0) while being solvent and healthy at taker initial margin once
    /// the perp leg is valued. Pre-fix, adjustMaker folded the quote leg into margin and reverted
    /// NegativeMargin before valPnl ever saw amount0, forcing the maker to prepay the quote debt.
    function test_adjustMaker_ConvertToTaker_SolventDespiteNegativeQuoteLeg() public {
        // a deep second maker2 position so capacity outlives maker1's exit while short OI is outstanding
        OpenMakerParams memory deepMakerParams = maker2Params();
        deepMakerParams.liquidity = DEEP_MAKER_LIQUIDITY;
        deepMakerParams.margin = DEEP_MAKER_MARGIN;
        openMaker(deepMakerParams);

        // taker2 sells down through maker1's range: maker1 accumulates perps and owes quote
        openTaker(takerParams(users.taker2, DEEP_SHORT_MARGIN, DEEP_SHORT_SIZE));

        // full exit, withdrawing margin so the remaining cash cannot cover the quote debt
        AdjustMakerParams memory exitParams =
            adjustMakerParams(posIds.maker1, -NEGATIVE_QUOTE_EXIT_WITHDRAWAL, -MAKER_1_LIQUIDITY.toInt128());
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        uint128 total = perp.solvencyState().totalMargin;
        int256 settled = perp.previewPosition(posIds.maker1).settledMargin;
        vm.prank(users.maker1);
        perp.adjustMaker(exitParams);

        Position memory converted = perp.positions(posIds.maker1);
        uint128 withdrawal = uint128(NEGATIVE_QUOTE_EXIT_WITHDRAWAL);
        assertEq(converted.margin, uint256(settled - NEGATIVE_QUOTE_EXIT_WITHDRAWAL).toUint128());
        assertEq(USDC.balanceOf(users.maker1), wallet + withdrawal);
        assertEq(USDC.balanceOf(address(perp)), perpBalance - withdrawal);
        assertEq(perp.solvencyState().totalMargin, total - withdrawal);
        assertGt(converted.delta.amount0(), 0, "residual perp long");
        assertLt(converted.delta.amount1(), 0, "quote leg preserved in the taker delta");
        // cash-only equity is negative: the pre-fix fold-and-gate reverted NegativeMargin here
        assertLt(int256(uint256(converted.margin)) + converted.delta.amount1(), 0);
        assertEq(perp.makerDetails(posIds.maker1).liquidity, 0);
    }

    function test_adjustMaker_FullExitConvertsRoundingDustToTaker() public {
        perp = createWidePerp();
        openMaker(
            makerParams(users.maker2, DUST_EXIT_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, MAKER_2_LIQUIDITY)
        );
        uint256 posId = openMaker(
            makerParams(users.maker1, DUST_EXIT_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY)
        );

        uint128 withdrawal = uint128(DUST_EXIT_WITHDRAWAL);
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        uint128 total = perp.solvencyState().totalMargin;
        uint256 next = perp.nextPosId();
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-DUST_EXIT_WITHDRAWAL, total - withdrawal);
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(OpenInterest(0, 1));
        vm.expectEmit(address(perp));
        emit IPerp.MakerConverted(
            posId,
            users.maker1,
            -DUST_EXIT_WITHDRAWAL,
            -MAKER_1_LIQUIDITY.toInt128(),
            0,
            0,
            toBalanceDelta(-1, -1),
            MIN_OPENING_MARGIN,
            0,
            0,
            MakerFunding(0, 0)
        );
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posId, -DUST_EXIT_WITHDRAWAL, -MAKER_1_LIQUIDITY.toInt128()));
        Maker memory emptyMaker;
        assertEq(perp.makerDetails(posId), emptyMaker);
        assertEq(perp.takerDetails(posId), Taker(0, 0));
        assertEq(perp.positions(posId).lastCumlFundingX96, 0);
        assertEq(USDC.balanceOf(users.maker1), wallet + withdrawal);
        assertEq(USDC.balanceOf(address(perp)), perpBalance - withdrawal);
        assertEq(perp.solvencyState().totalMargin, total - withdrawal);
        assertEq(perp.nextPosId(), next);

        Position memory pos = perp.positions(posId);
        assertEq(perp.positionOwner(posId), users.maker1, "position survives the full exit");
        assertEq(perp.makerDetails(posId).liquidity, 0);
        assertEq(pos.delta, toBalanceDelta(-1, -1), "rounding dust left as a short");
        assertEq(pos.margin, MIN_OPENING_MARGIN, "margin stays in the converted taker");
        assertEq(perp.openInterest(), OpenInterest(0, 1));
    }

    function test_adjustMaker_FlatCloseWithZeroEquityClearsPositionWithoutPayout() public {
        _checkFlatClose(0, false);
        _checkFlatClose(0, true);
    }

    function test_adjustMaker_PartialLiquidityRemovalBelowInitial() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setMakerMarginRatios(RAISED_MAKER_INIT_RATIO, MAKER_LIQ_RATIO, MAKER_BACKSTOP_RATIO);
        _checkLiquidityAdjustment(-1000);
        assertFalse(perp.previewPosition(posIds.maker1).meetsInitialMargin);
    }

    function test_adjustMaker_AddMarginBelowInitial() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setMakerMarginRatios(RAISED_MAKER_INIT_RATIO, MAKER_LIQ_RATIO, MAKER_BACKSTOP_RATIO);
        Position memory expected = maker1PosBefore;
        expected.margin += 1e6;
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(1e6, totalMarginBefore + 1e6);
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(
            posIds.maker1,
            users.maker1,
            1e6,
            0,
            0,
            0,
            expected.delta,
            expected.margin,
            MAKER_1_LIQUIDITY,
            0,
            MakerFunding(0, 0)
        );
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 1e6));
        assertEq(perp.positions(posIds.maker1), expected);
        assertEq(perp.makerDetails(posIds.maker1), maker1DetailsBefore);
        assertEq(USDC.balanceOf(users.maker1), wallet - 1e6);
        assertEq(USDC.balanceOf(address(perp)), perpBalance + 1e6);
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore + 1e6);
        assertFalse(perp.previewPosition(posIds.maker1).meetsInitialMargin);
    }

    function test_adjustMaker_SettlesFundingAndFees() public {
        openTaker1();
        openTaker2();
        moveIndexAndSettle(perp, INITIAL_INDEX * 101 / 100, 1 hours);
        PositionPreview memory pv = perp.previewPosition(posIds.maker1);
        assertNotEq(pv.pendingFunding, 0);
        assertGt(pv.pendingLpFees, 0);
        Position memory expected = perp.positions(posIds.maker1);
        expected.margin = uint256(pv.settledMargin).toUint128();
        expected.lastCumlFundingX96 = perp.cumulatives().fundingX96;
        Maker memory maker = perp.makerDetails(posIds.maker1);
        (int24 tick,,,) = perp.poolState();
        (maker.lastCumlFunding, maker.lastLpFeeGrowthInsideX128) =
            perp.makerCheckpoints(maker.tickLower, maker.tickUpper, tick);
        maker.lastFundingCorrectionX128 = perp.cumulatives().fundingCorrectionX128;
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        uint128 total = perp.solvencyState().totalMargin;
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(
            posIds.maker1,
            users.maker1,
            0,
            0,
            pv.pendingFunding,
            pv.pendingLpFees,
            expected.delta,
            expected.margin,
            maker.liquidity,
            expected.lastCumlFundingX96,
            maker.lastCumlFunding
        );
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));
        assertEq(perp.positions(posIds.maker1), expected);
        assertEq(perp.makerDetails(posIds.maker1), maker);
        assertEq(perp.solvencyState().totalMargin, total);
        assertEq(USDC.balanceOf(users.maker1), wallet);
        assertEq(USDC.balanceOf(address(perp)), perpBalance);
    }

    function test_adjustMaker_FlatClose() public {
        _checkFlatClose(MAKER_1_MARGIN - 1, false);
        _checkFlatClose(MAKER_1_MARGIN - 1, true);
    }

    function test_adjustMaker_BelowFloorWithoutWithdrawal() public {
        uint256 id = _openErodedFloorMaker();
        PositionPreview memory pv = perp.previewPosition(id);
        assertLt(pv.settledMargin, int256(uint256(MIN_OPENING_MARGIN)));
        Maker memory maker = perp.makerDetails(id);
        Position memory pos = perp.positions(id);
        (, uint160 sqrtPrice,,) = perp.poolState();
        pos.delta = pos.delta + removeLiquidityDelta(maker.tickLower, maker.tickUpper, 1000, sqrtPrice);
        pos.margin = uint256(pv.settledMargin).toUint128();
        pos.lastCumlFundingX96 = perp.cumulatives().fundingX96;
        (int24 tick,,,) = perp.poolState();
        (MakerFunding memory checkpoint,) = perp.makerCheckpoints(maker.tickLower, maker.tickUpper, tick);
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(
            id,
            users.maker2,
            0,
            -1000,
            pv.pendingFunding,
            pv.pendingLpFees,
            pos.delta,
            pos.margin,
            maker.liquidity - 1000,
            pos.lastCumlFundingX96,
            checkpoint
        );
        vm.prank(users.maker2);
        perp.adjustMaker(adjustMakerParams(id, 0, -1000));
        assertEq(perp.positions(id), pos);
    }

    // Helpers

    function _checkFlatClose(uint128 equity, bool negativeCash) internal {
        (uint256 posId, uint128 liquidity) = _flatMakerWithCloseEquity(equity.toInt256(), negativeCash);
        BalanceDelta delta;
        {
            Position memory position = perp.positions(posId);
            (, uint160 sqrtPrice,,) = perp.poolState();
            delta = position.delta + removeLiquidityDelta(FLAT_TICK_LOWER, FLAT_TICK_UPPER, liquidity, sqrtPrice);
        }
        if (equity != 0) {
            PositionPreview memory preview = perp.previewPosition(posId);
            assertFalse(preview.liquidatable);
            assertFalse(preview.backstoppable);
        }
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        uint256 nextPosId = perp.nextPosId();
        uint128 total = perp.solvencyState().totalMargin;
        FundingState memory funding = perp.fundingState();
        funding.makerLiquidity -= liquidity;

        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(FLAT_TICK_LOWER);
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(FLAT_TICK_UPPER);
        if (equity != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.MarginTransferred(-equity.toInt128(), total - equity);
        }
        vm.expectEmit(address(perp));
        emit IPerp.MakerClosed(
            posId,
            users.maker1,
            0,
            -liquidity.toInt128(),
            negativeCash ? CLOSE_FUNDING_OWED.toInt256() : int256(0),
            0,
            delta,
            0,
            0,
            0,
            MakerFunding(0, 0)
        );
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posId, users.maker1, address(0));
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posId, 0, -liquidity.toInt128()));

        Position memory emptyPosition;
        Maker memory emptyMaker;
        assertEq(perp.positions(posId), emptyPosition);
        assertEq(perp.makerDetails(posId), emptyMaker);
        assertEq(perp.positionOwner(posId), address(0));
        assertEq(perp.fundingState(), funding);
        assertEq(perp.openInterest(), OpenInterest(0, 0));
        assertEq(perp.nextPosId(), nextPosId);
        assertEq(perp.solvencyState().totalMargin, total - equity);
        assertEq(USDC.balanceOf(users.maker1), wallet + equity);
        assertEq(USDC.balanceOf(address(perp)), perpBalance - equity);
    }

    /// @dev Opens a second maker2 position over the maker 2 range at exactly the MIN_OPENING_MARGIN floor with
    /// dust liquidity, gives it perp inventory via a taker trade, then accrues funding against it so its settled
    /// margin erodes just below the floor (~4.93e6 with these constants).
    function _openErodedFloorMaker() internal returns (uint256 floorMakerId) {
        OpenMakerParams memory floorMakerParams = maker2Params();
        floorMakerParams.liquidity = FLOOR_MAKER_LIQUIDITY;
        floorMakerParams.margin = MIN_OPENING_MARGIN;
        floorMakerId = openMaker(floorMakerParams);

        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 days);
    }

    /// @dev No time or trades intervene: liquidity principal is the only change to the funded book.
    function _checkLiquidityAdjustment(int128 liquidityDelta) internal {
        LiquidityChangeExpected memory expected = _expectedLiquidityChange(liquidityDelta);
        expected.wallet = USDC.balanceOf(users.maker1);
        expected.perpBalance = USDC.balanceOf(address(perp));
        expected.nextId = perp.nextPosId();
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(expected.physical);
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(
            posIds.maker1,
            users.maker1,
            0,
            liquidityDelta,
            0,
            0,
            expected.position.delta,
            expected.position.margin,
            expected.maker.liquidity,
            0,
            MakerFunding(0, 0)
        );
        AdjustMakerParams memory params = adjustMakerParams(posIds.maker1, 0, liquidityDelta);
        params.amt0Limit = expected.amount0;
        params.amt1Limit = expected.amount1;
        vm.prank(users.maker1);
        perp.adjustMaker(params);

        assertEq(perp.positions(posIds.maker1), expected.position);
        assertEq(perp.makerDetails(posIds.maker1), expected.maker);
        assertEq(perp.fundingState(), expected.funding);
        PhysicalCapacity memory actual = perp.rawPhysicalCapacity();
        assertEq(actual, expected.physical);
        assertEq(perp.solvencyState(), SolvencyState(0, totalMarginBefore));
        assertEq(perp.openInterest(), OpenInterest(0, 0));
        assertEq(perp.feeFund(), FeeFund(0, 0, 0));
        assertEq(USDC.balanceOf(users.maker1), expected.wallet);
        assertEq(USDC.balanceOf(address(perp)), expected.perpBalance);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.nextPosId(), expected.nextId);
        Capacity memory cap = perp.capacity();
        // Economic capacity floors combined depth, so separately rounded increments differ by <= 1 atom.
        assertApproxEqAbs(cap.long, expected.capacity.long, 1);
        assertApproxEqAbs(cap.short, expected.capacity.short, 1);
    }

    function _expectedLiquidityChange(int128 liquidityDelta) internal view returns (LiquidityChangeExpected memory e) {
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint160 upper = TickMath.getSqrtPriceAtTick(MAKER_1_TICK_UPPER);
        bool add = liquidityDelta > 0;
        uint128 amount = uint128(liquidityDelta.abs());
        (e.amount0, e.amount1) = principalAmounts(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, amount, sqrtPrice, add);
        BalanceDelta change = add
            ? addLiquidityDelta(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, amount, sqrtPrice)
            : removeLiquidityDelta(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, amount, sqrtPrice);
        int128 delta0 = change.amount0();
        int128 delta1 = change.amount1();
        e.position = maker1PosBefore;
        e.position.delta = toBalanceDelta(e.position.delta.amount0() + delta0, e.position.delta.amount1() + delta1);
        e.maker = maker1DetailsBefore;
        e.maker.liquidity = uint128(int128(e.maker.liquidity) + liquidityDelta);
        e.funding = perp.fundingState();
        e.funding.baseX96 += int256(delta0) * INT_Q96;
        e.funding.inventoryX96 += int256(liquidityDelta) * int256(Q192 / sqrtPrice - Q192 / upper);
        e.funding.makerLiquidity = uint256(int256(e.funding.makerLiquidity) + liquidityDelta);
        e.physical = perp.rawPhysicalCapacity();
        PhysicalCapacity memory contribution =
            physicalCapacityX64(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, amount, sqrtPrice);
        uint256 belowX64 = contribution.longCloseX64;
        uint256 aboveX64 = contribution.shortCloseX64;
        e.physical.longCloseX64 = add ? e.physical.longCloseX64 + belowX64 : e.physical.longCloseX64 - belowX64;
        e.physical.shortCloseX64 = add ? e.physical.shortCloseX64 + aboveX64 : e.physical.shortCloseX64 - aboveX64;
        Capacity memory beforeContribution = makerCapacity(perp, maker1DetailsBefore);
        Capacity memory afterContribution = makerCapacity(perp, e.maker);
        e.capacity.long = longCapBefore - beforeContribution.long + afterContribution.long;
        e.capacity.short = shortCapBefore - beforeContribution.short + afterContribution.short;
    }

    function _flatMakerWithCloseEquity(
        int256 equity,
        bool negativeCash
    )
        internal
        returns (uint256 posId, uint128 liquidity)
    {
        OpenMakerParams memory params = flatMakerParams();
        posId = openMaker(params);
        liquidity = params.liquidity;
        Position memory pos = perp.positions(posId);
        assertEq(pos.delta.amount0(), 0, "flat close must bypass taker conversion");
        (, uint160 sqrtPrice,,) = perp.poolState();
        (, uint256 quoteReturned) = principalAmounts(params.tickLower, params.tickUpper, liquidity, sqrtPrice, false);
        int256 quoteResidual = int256(pos.delta.amount1()) + int256(quoteReturned);
        assertEq(quoteResidual, -1, "remove rounds down after open rounds up");

        if (negativeCash) {
            // Set the quote credit and funding debt. The close removes liquidity through V4.
            int128 quoteBalance = (CLOSE_FUNDING_DEFICIT.toInt256() + equity).toInt128();
            pos.delta = toBalanceDelta(0, quoteBalance - quoteReturned.toInt128());
            perp.setPositionDelta(posId, pos.delta);
            Maker memory maker = perp.makerDetails(posId);
            maker.lastFundingCorrectionX128 -= (uint256(CLOSE_FUNDING_OWED) * Q128 / liquidity).toInt256();
            perp.setMaker(posId, maker);

            PositionPreview memory preview = perp.previewPosition(posId);
            assertEq(preview.pendingFunding, CLOSE_FUNDING_OWED.toInt256());
            assertEq(preview.pendingLpFees, 0);
            assertEq(preview.settledMargin, -CLOSE_FUNDING_DEFICIT.toInt256());
            assertEq(preview.equity, equity);
        } else {
            perp.setPositionMargin(posId, uint256(equity - quoteResidual).toUint128());
        }
    }
}
