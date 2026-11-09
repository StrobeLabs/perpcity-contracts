// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import {
    INT_Q96,
    MAX_TICK,
    MIN_OPENING_MARGIN,
    MIN_TICK,
    POOL_MANAGER,
    Q192,
    TICK_SPACING,
    USDC
} from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    BalanceDelta,
    Capacity,
    Cumulatives,
    ExitRateLimit,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    Modules,
    MoveMakerParams,
    OpenInterest,
    OpenMakerParams,
    PhysicalCapacity,
    Position,
    PositionPreview,
    SolvencyState,
    Taker,
    TickInfo
} from "src/libraries/Structs.sol";
import { Base } from "./../../Base.sol";
import { SettableFunding } from "./../../mocks/Funding.sol";
import { FlatMarginRatios } from "./../../mocks/MarginRatios.sol";
import { WidePriceImpact } from "./../../mocks/PriceImpact.sol";

/// @dev Regression coverage for moveMaker constraints: owner-only, no mid-move conversion, no checkpoint-jump
/// fee mint, and net physical-capacity checks.
contract MoveMakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;

    struct MoveExpected {
        Position position;
        Maker maker;
        FundingState funding;
        PhysicalCapacity physical;
        Capacity capacity;
        uint256 wallet;
        uint256 perpBalance;
        uint256 nextId;
        Cumulatives cumulatives;
        OpenInterest oi;
        SolvencyState solvency;
        FeeFund fees;
    }

    // One tick-spacing shift of maker1's range — comparable notional, distinct ticks.
    int24 internal constant NEW_TICK_LOWER = MAKER_1_TICK_LOWER + TICK_SPACING;
    int24 internal constant NEW_TICK_UPPER = MAKER_1_TICK_UPPER + TICK_SPACING;

    // a wide range below the default price and the margin that backs it
    int24 internal constant WIDE_TICK_LOWER = 33_000;
    uint128 internal constant WIDE_MARGIN = 1000e6;

    // margin a move deposits
    uint128 internal constant MOVE_DEPOSIT = 10e6;

    function setUp() public override {
        super.setUp();
        Modules memory m = modules;
        // Loose init so a same-liquidity tick shift is not rejected for admission alone.
        m.marginRatios = _looseMarginRatios();
        perp = createPerp(m);
        controller = IWithdrawalController(perp.withdrawalController());

        openMaker1();
    }

    // Reverts

    function test_moveMaker_Reverts_UnauthorizedCaller() public {
        expectRevert_UnauthorizedCaller(abi.encodeCall(perp.moveMaker, (_moveParams(posIds.maker1, MAKER_1_LIQUIDITY))));
    }

    function test_moveMaker_Reverts_IdenticalTicks() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.tickLower = MAKER_1_TICK_LOWER;
        p.tickUpper = MAKER_1_TICK_UPPER;
        vm.expectRevert(Errors.IdenticalTicks.selector);
        vm.prank(users.maker1);
        perp.moveMaker(p);
    }

    function test_moveMaker_Reverts_ZeroLiquidity() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, 0);
        vm.expectRevert(Errors.ZeroLiquidity.selector);
        vm.prank(users.maker1);
        perp.moveMaker(p);
    }

    function test_moveMaker_Reverts_NonMakerPosition() public {
        openTaker1();
        expectRevert_NonMakerPosition(
            users.taker1, abi.encodeCall(perp.moveMaker, (_moveParams(posIds.taker1, MAKER_1_LIQUIDITY)))
        );
    }

    function test_moveMaker_Reverts_DeadlineExpired() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.deadline = uint64(block.timestamp - 1);
        expectRevert_DeadlineExpired(users.maker1, abi.encodeCall(perp.moveMaker, (p)));
    }

    function test_moveMaker_Reverts_TicksOutOfBounds() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.tickLower = MIN_TICK - TICK_SPACING;
        _assertMoveReverts(p, Errors.TicksOutOfBounds.selector);
    }

    function test_moveMaker_Reverts_TicksOutOfBounds_UpperOnly() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.tickUpper = MAX_TICK + TICK_SPACING;
        _assertMoveReverts(p, Errors.TicksOutOfBounds.selector);
    }

    // Existing owned maker, valid deadline and range: settle margin before replacing liquidity.
    function test_moveMaker_Reverts_MarginTooLow_WithdrawalBelowMinimum() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY / 100);
        p.marginDelta = int128(MIN_OPENING_MARGIN) - int128(MAKER_1_MARGIN) - 1;
        _assertMoveReverts(p, Errors.MarginTooLow.selector);
    }

    // Both liquidity legs fit their limits: the replacement must contribute whole-atom capacity.
    function test_moveMaker_Reverts_ZeroCapacity() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, 1);
        _assertMoveReverts(p, Errors.ZeroCapacity.selector);
    }

    /// @dev A sole-maker replacement must not carry old swap-rounding residue into its new capacity.
    function test_moveMaker_Reverts_ShortCloseCapacityExceeded_SoleReplacement() public {
        WidePriceImpact wide = new WidePriceImpact();
        vm.label(address(wide), "WidePriceImpact");
        vm.prank(address(governor));
        perp.setPriceImpactModule(wide);

        OpenMakerParams memory m = makerParams(users.maker1, WIDE_MARGIN, WIDE_TICK_LOWER, 44_700, MAKER_1_LIQUIDITY);
        uint256 remainingMakerId = openMaker(m);

        openTaker(takerParams(users.taker2, WIDE_MARGIN, -3e6, type(uint256).max));

        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -int128(MAKER_1_LIQUIDITY)));
        assertEq(perp.fundingState().makerLiquidity, m.liquidity, "one maker range remains");

        (, uint160 sqrtPrice,,) = perp.poolState();
        assertLt(sqrtPrice, TickMath.getSqrtPriceAtTick(MAKER_1_TICK_LOWER), "short crossed the narrow maker boundary");
        MoveMakerParams memory p = _moveParams(remainingMakerId, m.liquidity);
        p.tickLower = m.tickLower + TICK_SPACING;
        p.tickUpper = m.tickUpper + TICK_SPACING;
        uint160 lower = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 upper = TickMath.getSqrtPriceAtTick(p.tickUpper);
        (uint256 fullShortX64,) = perp.calcCapacityX64(sqrtPrice, lower, upper, p.liquidity);
        uint128 shortOi = perp.openInterest().short;
        p.liquidity = uint128(uint256(p.liquidity) * (uint256(shortOi) << 64) / fullShortX64);

        // Independent V4 principal calculation: the replacement lacks one atom needed by the short.
        uint256 replacementShort = SqrtPriceMath.getAmount0Delta(sqrtPrice, upper, p.liquidity, false);
        assertEq(shortOi, 3_000_000);
        assertEq(replacementShort, 2_999_999);
        assertGe(SqrtPriceMath.getAmount0Delta(lower, sqrtPrice, p.liquidity, false), perp.openInterest().long);

        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        vm.prank(users.maker1);
        perp.moveMaker(p);
    }

    function test_moveMaker_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(
            users.maker1, abi.encodeCall(perp.moveMaker, (_moveParams(999, MAKER_1_LIQUIDITY)))
        );
    }

    function test_moveMaker_Reverts_MinAmtUnmet() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.removeAmt0Min = type(uint256).max;
        _assertMoveReverts(p, Errors.MinAmtUnmet.selector);
    }

    function test_moveMaker_Reverts_MaxAmtExceeded() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.addAmt0Max = 0;
        _assertMoveReverts(p, Errors.MaxAmtExceeded.selector);
    }

    function test_moveMaker_Reverts_Overflow_NegativeSettledMargin() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.marginDelta = -int128(MAKER_1_MARGIN) - 1;
        _assertMoveReverts(p, SafeCastLib.Overflow.selector);
    }

    function test_moveMaker_Reverts_MarginRatioTooLow() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY * 100);
        _assertMoveReverts(p, Errors.MarginRatioTooLow.selector);
    }

    // Happy paths

    function test_moveMaker_PhysicalCapacityNet_DoesNotFalseRevert() public {
        openTaker1();

        vm.prank(users.maker1);
        perp.moveMaker(_moveParams(posIds.maker1, MAKER_1_LIQUIDITY));
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.makerDetails(posIds.maker1).tickLower, NEW_TICK_LOWER);
    }

    function test_moveMaker_PreservesTradedResidualWithoutConversion() public {
        // Below-price liquidity backs the long, but cannot back the maker's converted short.
        openMaker(makerParams(users.maker2, WIDE_MARGIN, WIDE_TICK_LOWER, MAKER_1_TICK_LOWER, MAKER_1_LIQUIDITY));
        openTaker1();

        Position memory beforePos = perp.positions(posIds.maker1);
        OpenInterest memory beforeOi = perp.openInterest();
        (, uint160 sqrtPrice,,) = perp.poolState();
        int256 residual = int256(beforePos.delta.amount0())
            + int256(
                SqrtPriceMath.getAmount0Delta(
                    sqrtPrice, TickMath.getSqrtPriceAtTick(MAKER_1_TICK_UPPER), MAKER_1_LIQUIDITY, false
                )
            );
        assertLt(residual, -TAKER_1_PERP_DELTA / 2, "trade leaves substantial short exposure");
        assertEq(beforeOi.short, 0, "removal fails on converted OI, not existing short OI");

        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        int256 replacementPerps = int256(
            SqrtPriceMath.getAmount0Delta(sqrtPrice, TickMath.getSqrtPriceAtTick(p.tickUpper), p.liquidity, true)
        );
        int256 expectedQuote = int256(beforePos.delta.amount1())
            + int256(
                SqrtPriceMath.getAmount1Delta(
                    TickMath.getSqrtPriceAtTick(MAKER_1_TICK_LOWER), sqrtPrice, MAKER_1_LIQUIDITY, false
                )
            )
            - int256(
                SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(p.tickLower), sqrtPrice, p.liquidity, true)
            );
        vm.prank(users.maker1);
        perp.moveMaker(p);
        assertEq(
            perp.positions(posIds.maker1).delta,
            toBalanceDelta((residual - replacementPerps).toInt128(), expectedQuote.toInt128())
        );
        assertEq(perp.takerDetails(posIds.maker1), Taker(0, 0), "move must not install taker checkpoints");
        assertEq(perp.makerDetails(posIds.maker1).liquidity, p.liquidity);
        assertEq(perp.makerDetails(posIds.maker1).tickLower, p.tickLower);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.openInterest(), beforeOi);
    }

    function test_moveMaker_AcceptsWithdrawalLeavingExactMinimumMargin() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY / 100);
        p.marginDelta = int128(MIN_OPENING_MARGIN) - int128(MAKER_1_MARGIN);
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        Position memory before = perp.positions(posIds.maker1);
        FundingState memory funding = perp.fundingState();
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint160 upper = TickMath.getSqrtPriceAtTick(p.tickUpper);
        funding.inventoryX96 = int256(uint256(p.liquidity)) * int256(Q192 / sqrtPrice - Q192 / upper);
        funding.makerLiquidity = p.liquidity;
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(p.marginDelta, uint128(MIN_OPENING_MARGIN));
        vm.expectEmit(address(perp));
        emit IPerp.MakerMoved(
            posIds.maker1,
            users.maker1,
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            p.tickLower,
            p.tickUpper,
            MAKER_1_LIQUIDITY,
            p.liquidity,
            p.marginDelta,
            0,
            0
        );
        vm.prank(users.maker1);
        perp.moveMaker(p);
        Position memory after_ = perp.positions(posIds.maker1);
        // The only raw funded-base change is this existing position's new perp debt.
        funding.baseX96 += (int256(after_.delta.amount0()) - before.delta.amount0()) * INT_Q96;
        assertEq(perp.fundingState(), funding);
        assertEq(after_.margin, MIN_OPENING_MARGIN);
        assertEq(USDC.balanceOf(users.maker1), wallet + MAKER_1_MARGIN - MIN_OPENING_MARGIN);
        assertEq(USDC.balanceOf(address(perp)), perpBalance - MAKER_1_MARGIN + MIN_OPENING_MARGIN);
        assertEq(perp.solvencyState().totalMargin, MIN_OPENING_MARGIN);
        assertEq(perp.makerDetails(posIds.maker1).liquidity, p.liquidity);
    }

    function test_moveMaker_RewritesRangeSamePosId() public {
        Modules memory m = modules;
        SettableFunding fixedFunding = new SettableFunding();
        vm.label(address(fixedFunding), "SettableFunding");
        fixedFunding.setRate(0.01e18);
        m.funding = fixedFunding;
        m.marginRatios = _looseMarginRatios();
        perp = createPerp(m);
        uint256 seed = openMaker(flatMakerParams());
        skip(1 hours);
        perp.touch();
        openMaker1();
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(seed, 0, -int128(FLAT_LIQUIDITY)));
        Cumulatives memory cumls = perp.cumulatives();
        assertNotEq(cumls.fundingX96, 0);
        assertNotEq(perp.tickInfo(MAKER_1_TICK_LOWER).cumlFundingOppX96, 0);
        MoveMakerParams memory params = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        MoveExpected memory e;
        e.nextId = perp.nextPosId();
        e.position = perp.positions(posIds.maker1);
        e.maker = perp.makerDetails(posIds.maker1);
        (, uint160 sqrtPrice,,) = perp.poolState();
        BalanceDelta removal = removeLiquidityDelta(e.maker.tickLower, e.maker.tickUpper, e.maker.liquidity, sqrtPrice);
        BalanceDelta addition = addLiquidityDelta(params.tickLower, params.tickUpper, params.liquidity, sqrtPrice);
        e.position.delta = e.position.delta + removal + addition;
        e.funding = perp.fundingState();
        e.funding.baseX96 += int256(removal.amount0() + addition.amount0()) * INT_Q96;
        e.funding.inventoryX96 = int256(uint256(params.liquidity))
            * int256(Q192 / sqrtPrice - Q192 / TickMath.getSqrtPriceAtTick(params.tickUpper));
        e.physical = physicalCapacityX64(params.tickLower, params.tickUpper, params.liquidity, sqrtPrice);
        e.maker.tickLower = params.tickLower;
        e.maker.tickUpper = params.tickUpper;
        e.capacity = makerCapacity(perp, e.maker);
        e.wallet = USDC.balanceOf(users.maker1);
        e.perpBalance = USDC.balanceOf(address(perp));
        e.solvency = perp.solvencyState();
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(MAKER_1_TICK_LOWER);
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(MAKER_1_TICK_UPPER);
        vm.expectEmit(address(perp));
        emit IPerp.TickInitialized(NEW_TICK_LOWER, cumls.fundingX96, cumls.fundingDivSqrtPX192);
        vm.expectEmit(address(perp));
        emit IPerp.TickInitialized(NEW_TICK_UPPER, 0, 0);
        vm.expectEmit(address(perp), 1);
        emit IPerp.PhysicalCapacityUpdated(e.physical);
        vm.expectEmit(address(perp));
        emit IPerp.CapacityUpdated(e.capacity);
        vm.expectEmit(address(perp));
        emit IPerp.MakerMoved(
            posIds.maker1,
            users.maker1,
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            NEW_TICK_LOWER,
            NEW_TICK_UPPER,
            MAKER_1_LIQUIDITY,
            MAKER_1_LIQUIDITY,
            0,
            0,
            0
        );
        expectNoOwnerUpdate(perp);
        vm.prank(users.maker1);
        perp.moveMaker(params);
        TickInfo memory empty;
        assertEq(perp.tickInfo(MAKER_1_TICK_LOWER), empty);
        assertEq(perp.tickInfo(MAKER_1_TICK_UPPER), empty);
        assertEq(perp.positions(posIds.maker1), e.position);
        assertEq(perp.makerDetails(posIds.maker1), e.maker);
        assertEq(perp.fundingState(), e.funding);
        assertEq(perp.rawPhysicalCapacity(), e.physical);
        assertEq(perp.capacity(), e.capacity);
        assertEq(perp.solvencyState(), e.solvency);
        assertEq(USDC.balanceOf(users.maker1), e.wallet);
        assertEq(USDC.balanceOf(address(perp)), e.perpBalance);
        assertEq(perp.nextPosId(), e.nextId);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
    }

    function test_moveMaker_NoCheckpointJumpFeeMint_AfterAccrual() public {
        openTaker1();
        updateBeacon(INITIAL_INDEX * 11 / 10);
        perp.touch();
        skip(1 hours);
        perp.touch();
        // The destination range starts later, giving its checkpoints a distinct history.
        uint256 otherId =
            openMaker(makerParams(users.maker2, MAKER_2_MARGIN, NEW_TICK_LOWER, NEW_TICK_UPPER, MAKER_1_LIQUIDITY));
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, 0.01e6));
        skip(1 hours);
        perp.touch();
        PositionPreview memory pv = perp.previewPosition(posIds.maker1);
        assertNotEq(pv.pendingFunding, 0);
        assertGt(pv.pendingLpFees, 0);

        MoveExpected memory e;
        e.position = perp.positions(posIds.maker1);
        e.position.margin = uint256(pv.settledMargin).toUint128();
        e.position.lastCumlFundingX96 = perp.cumulatives().fundingX96;
        Maker memory old = perp.makerDetails(posIds.maker1);
        e.cumulatives = perp.cumulatives();
        e.funding = perp.fundingState();
        {
            (int24 tick, uint160 sqrtPrice,,) = perp.poolState();
            (MakerFunding memory newCheckpoint, uint256 newLpCheckpoint) =
                perp.makerCheckpoints(NEW_TICK_LOWER, NEW_TICK_UPPER, tick);
            assertGt(newLpCheckpoint, 0, "destination range has accrued history");
            assertTrue(newLpCheckpoint != old.lastLpFeeGrowthInsideX128, "range checkpoints must be distinguishable");
            assertTrue(
                newCheckpoint.withinInventoryX192 != old.lastCumlFunding.withinInventoryX192,
                "funding history differs too"
            );
            uint160 oldLower = TickMath.getSqrtPriceAtTick(old.tickLower);
            uint160 oldUpper = TickMath.getSqrtPriceAtTick(old.tickUpper);
            uint160 newLower = TickMath.getSqrtPriceAtTick(NEW_TICK_LOWER);
            uint160 newUpper = TickMath.getSqrtPriceAtTick(NEW_TICK_UPPER);
            int256 delta0 = int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, oldUpper, old.liquidity, false))
                - int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, newUpper, old.liquidity, true));
            int256 delta1 = int256(SqrtPriceMath.getAmount1Delta(oldLower, sqrtPrice, old.liquidity, false))
                - int256(SqrtPriceMath.getAmount1Delta(newLower, sqrtPrice, old.liquidity, true));
            e.position.delta = toBalanceDelta(
                int128(int256(e.position.delta.amount0()) + delta0), int128(int256(e.position.delta.amount1()) + delta1)
            );
            e.maker = Maker(
                NEW_TICK_LOWER,
                NEW_TICK_UPPER,
                old.liquidity,
                newLpCheckpoint,
                newCheckpoint,
                e.cumulatives.fundingCorrectionX128
            );
            e.funding.baseX96 += delta0 * INT_Q96;
            e.funding.inventoryX96 += int256(uint256(old.liquidity))
            * (int256(Q192 / oldUpper) - int256(Q192 / newUpper));
        }
        e.oi = perp.openInterest();
        e.solvency = perp.solvencyState();
        e.fees = perp.feeFund();
        e.wallet = USDC.balanceOf(users.maker1);
        e.perpBalance = USDC.balanceOf(address(perp));
        bytes memory otherBefore = abi.encode(
            perp.positions(otherId), perp.makerDetails(otherId), perp.takerDetails(otherId), perp.positionOwner(otherId)
        );
        vm.expectEmit(address(perp));
        emit IPerp.MakerMoved(
            posIds.maker1,
            users.maker1,
            old.tickLower,
            old.tickUpper,
            NEW_TICK_LOWER,
            NEW_TICK_UPPER,
            old.liquidity,
            old.liquidity,
            0,
            pv.pendingFunding,
            pv.pendingLpFees
        );
        vm.prank(users.maker1);
        perp.moveMaker(_moveParams(posIds.maker1, MAKER_1_LIQUIDITY));

        assertEq(
            abi.encode(
                perp.positions(otherId),
                perp.makerDetails(otherId),
                perp.takerDetails(otherId),
                perp.positionOwner(otherId)
            ),
            otherBefore,
            "destination maker record changed"
        );
        // Only the old range earns fees; the new range records its own existing history.
        assertEq(perp.positions(posIds.maker1), e.position);
        assertEq(perp.makerDetails(posIds.maker1), e.maker);
        assertEq(perp.fundingState(), e.funding);
        assertEq(perp.openInterest(), e.oi);
        assertEq(perp.solvencyState(), e.solvency);
        assertEq(perp.feeFund(), e.fees);
        assertEq(USDC.balanceOf(users.maker1), e.wallet);
        assertEq(USDC.balanceOf(address(perp)), e.perpBalance);
        assertMakerSettled(perp, posIds.maker1);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
    }

    function test_moveMaker_Deposit() public {
        openTaker1();
        SettableFunding fixedFunding = new SettableFunding();
        vm.label(address(fixedFunding), "SettableFunding");
        fixedFunding.setRate(0.01e18);
        vm.prank(address(governor));
        perp.setFundingModule(fixedFunding);
        skip(1 hours);
        perp.touch();
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));
        Cumulatives memory cumls = perp.cumulatives();
        assertNotEq(cumls.fundingX96, 0);
        uint128 marginBefore = perp.positions(posIds.maker1).margin;
        uint256 totalBefore = perp.solvencyState().totalMargin;
        uint256 wallet = USDC.balanceOf(users.maker1);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        p.tickLower = MAKER_1_TICK_LOWER;
        p.marginDelta = int128(MOVE_DEPOSIT);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(int128(MOVE_DEPOSIT), uint128(totalBefore + MOVE_DEPOSIT));
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(MAKER_1_TICK_LOWER);
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(MAKER_1_TICK_UPPER);
        vm.expectEmit(address(perp));
        emit IPerp.TickInitialized(MAKER_1_TICK_LOWER, cumls.fundingX96, cumls.fundingDivSqrtPX192);
        vm.expectEmit(address(perp));
        emit IPerp.TickInitialized(NEW_TICK_UPPER, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.MakerMoved(
            posIds.maker1,
            users.maker1,
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            p.tickLower,
            p.tickUpper,
            MAKER_1_LIQUIDITY,
            p.liquidity,
            int128(MOVE_DEPOSIT),
            0,
            0
        );
        vm.prank(users.maker1);
        perp.moveMaker(p);
        assertEq(perp.positions(posIds.maker1).margin, marginBefore + MOVE_DEPOSIT);
        assertEq(perp.solvencyState().totalMargin, totalBefore + MOVE_DEPOSIT);
        assertEq(USDC.balanceOf(users.maker1), wallet - MOVE_DEPOSIT);
        assertEq(USDC.balanceOf(address(perp)), perpBalance + MOVE_DEPOSIT);
    }

    function test_moveMaker_PreservesOtherMakerCapacity() public {
        openMaker2();
        _assertNetCapacityMove(false);
    }

    function test_moveMaker_ClampsRemovalAtZero() public {
        openMaker2();
        perp.setRawPhysicalCapacity(PhysicalCapacity(1, 1));
        _assertNetCapacityMove(true);
    }

    function test_moveMaker_AcceptsInclusiveTickBounds() public {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY / 100);
        p.tickLower = MIN_TICK;
        p.tickUpper = MAX_TICK;
        vm.prank(users.maker1);
        perp.moveMaker(p);
        assertEq(perp.makerDetails(posIds.maker1).tickLower, MIN_TICK);
        assertEq(perp.makerDetails(posIds.maker1).tickUpper, MAX_TICK);
    }

    function test_moveMaker_BelowFloorWithoutWithdrawal() public {
        perp.setPositionMargin(posIds.maker1, MIN_OPENING_MARGIN - 1);
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY / 100);
        vm.prank(users.maker1);
        perp.moveMaker(p);
        assertEq(perp.positions(posIds.maker1).margin, MIN_OPENING_MARGIN - 1);
    }

    /// @dev Compare both public paths from the same snapshot with exact equality, including pool ticks
    /// and checkpoints. Full closes realize quote dust and consume payout capacity; moves retain the id.
    function test_moveMaker_MatchesCloseAndReopenEconomics() public {
        uint256 initial = vm.snapshotState();
        int128[2] memory marginDeltas = [int128(0), -int128(1e6)];
        for (uint256 scenario; scenario < marginDeltas.length; ++scenario) {
            if (scenario != 0) assertTrue(vm.revertToState(initial));
            _assertCloseAndReopenEquivalence(scenario == 1, marginDeltas[scenario]);
        }
    }

    // Helpers

    /// @dev Moves `posId` to the range one tick spacing above maker 1's.
    function _moveParams(uint256 posId, uint128 liquidity) internal pure returns (MoveMakerParams memory) {
        return moveMakerParams(posId, NEW_TICK_LOWER, NEW_TICK_UPPER, liquidity, 0);
    }

    /// @dev Loose maker ratios: the default taker ratios on both sides.
    function _looseMarginRatios() internal returns (FlatMarginRatios ratios) {
        ratios = new FlatMarginRatios(
            TAKER_INIT_RATIO,
            TAKER_LIQ_RATIO,
            TAKER_BACKSTOP_RATIO,
            TAKER_INIT_RATIO,
            TAKER_LIQ_RATIO,
            TAKER_BACKSTOP_RATIO
        );
        vm.label(address(ratios), "LooseMarginRatios");
    }

    // A full close realizes the old USD balance into margin. Undo only that reclassification
    // on the close/reopen branch so the comparison includes every raw balance and checkpoint.
    function _economicState(uint256 posId, int256 realizedQuote) internal view returns (bytes32) {
        Position memory pos = perp.positions(posId);
        pos.margin = uint256(int256(uint256(pos.margin)) - realizedQuote).toUint128();
        pos.delta = toBalanceDelta(pos.delta.amount0(), int128(int256(pos.delta.amount1()) + realizedQuote));
        // Hash fields in groups because encoding every field together exceeds the stack limit without via_ir.
        return keccak256(
            abi.encode(_positionStateHash(posId, pos), _accountingStateHash(), _poolStateHash(), _custodyStateHash())
        );
    }

    function _positionStateHash(uint256 posId, Position memory pos) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                pos,
                perp.positionOwner(posId),
                perp.makerDetails(posId),
                perp.fundingState(),
                perp.capacity(),
                perp.rawPhysicalCapacity()
            )
        );
    }

    function _accountingStateHash() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                perp.solvencyState(),
                perp.feeFund(),
                perp.openInterest(),
                perp.cumulatives(),
                perp.rates(),
                perp.utilizationBand()
            )
        );
    }

    function _poolStateHash() internal view returns (bytes32) {
        (int24 tick, uint160 sqrtPrice, uint256 price, uint128 liquidity) = perp.poolState();
        return keccak256(abi.encode(tick, sqrtPrice, price, liquidity));
    }

    function _custodyStateHash() internal view returns (bytes32) {
        IWithdrawalController c = controller;
        return keccak256(
            abi.encode(
                c.totalReserved(),
                c.nextClaimId(),
                USDC.balanceOf(address(perp)),
                USDC.balanceOf(users.maker1),
                USDC.balanceOf(users.maker2),
                POOL_MANAGER.balanceOf(address(perp), uint256(uint160(Currency.unwrap(perp.currency0())))),
                POOL_MANAGER.balanceOf(address(perp), uint256(uint160(Currency.unwrap(perp.currency1())))),
                USDC.balanceOf(address(c))
            )
        );
    }

    function _assertMoveReverts(MoveMakerParams memory p, bytes4 revertSelector) internal {
        vm.expectRevert(revertSelector);
        vm.prank(users.maker1);
        perp.moveMaker(p);
    }

    function _assertNetCapacityMove(bool clamped) internal {
        MoveMakerParams memory p = _moveParams(posIds.maker1, MAKER_1_LIQUIDITY);
        (, uint160 sqrtPrice,,) = perp.poolState();
        PhysicalCapacity memory raw = perp.rawPhysicalCapacity();
        PhysicalCapacity memory removal =
            physicalCapacityX64(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY, sqrtPrice);
        PhysicalCapacity memory addition = physicalCapacityX64(p.tickLower, p.tickUpper, p.liquidity, sqrtPrice);
        PhysicalCapacity memory expected = clamped
            ? addition
            : PhysicalCapacity(
                raw.longCloseX64 - removal.longCloseX64 + addition.longCloseX64,
                raw.shortCloseX64 - removal.shortCloseX64 + addition.shortCloseX64
            );
        vm.expectEmit(address(perp), 1);
        emit IPerp.PhysicalCapacityUpdated(expected);
        vm.prank(users.maker1);
        perp.moveMaker(p);
        assertEq(perp.rawPhysicalCapacity(), expected);
    }

    function _assertCloseAndReopenEquivalence(bool accrued, int128 marginDelta) internal {
        // A below-price maker closes outright; an in-range maker can instead convert perp dust to a taker.
        OpenMakerParams memory old =
            makerParams(users.maker2, MAKER_2_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);
        uint256 oldId = openMaker(old);
        if (accrued) {
            openTaker1();
            skip(2 hours);
            assertGt(perp.previewPosition(oldId).pendingLpFees, 0, "exercise old-range fee settlement");
        }
        assertEq(perp.positions(oldId).delta.amount0(), 0, "fixture must close without taker conversion");
        MoveMakerParams memory move = _moveParams(oldId, 80_000_000);
        if (!accrued) {
            move.tickLower = old.tickLower + TICK_SPACING;
            move.tickUpper = old.tickUpper; // Shared tick, versus an active replacement range after accrual.
        }
        move.marginDelta = marginDelta;
        int256 realizedQuote = int256(perp.positions(oldId).delta.amount1())
            + int256(
                SqrtPriceMath.getAmount1Delta(
                    TickMath.getSqrtPriceAtTick(old.tickLower),
                    TickMath.getSqrtPriceAtTick(old.tickUpper),
                    old.liquidity,
                    false
                )
            );
        uint256 nextBefore = perp.nextPosId();
        uint256 snapshot = vm.snapshotState();
        vm.prank(users.maker2);
        perp.moveMaker(move);
        bytes32 movedState = _economicState(oldId, 0);
        bytes32 movedPool = _poolMoveState(old, move, oldId);
        ExitRateLimit memory movedLimit = _exitRateLimit();
        assertEq(perp.nextPosId(), nextBefore, "move retains the allocator");
        assertEq(perp.positionOwner(oldId), users.maker2, "move retains ownership");

        assertTrue(vm.revertToState(snapshot));
        (uint256 newId, uint128 payout) = _closeAndReopen(oldId, old, move);
        assertTrue(realizedQuote != 0, "exercise quote rounding reclassification");
        assertEq(_economicState(newId, realizedQuote), movedState, "exact economic state and funding books");
        assertEq(_poolMoveState(old, move, newId), movedPool, "exact pool positions, ticks, and bitmap");
        assertEq(newId, nextBefore, "reference mints a replacement id");
        assertEq(perp.nextPosId(), nextBefore + 1);
        ExitRateLimit memory reopenedLimit = _exitRateLimit();
        assertEq(uint256(movedLimit.available) - reopenedLimit.available, payout, "full close consumes payout capacity");
        reopenedLimit.available = movedLimit.available;
        assertEq(reopenedLimit, movedLimit, "remaining controller state");
    }

    /// @dev Closes `oldId` with `adjustMaker`, then reinvests the close payout in the move's range.
    /// Returns the replacement ID and the reinvested payout for comparison with `moveMaker`.
    function _closeAndReopen(
        uint256 oldId,
        OpenMakerParams memory old,
        MoveMakerParams memory move
    )
        internal
        returns (uint256 newId, uint128 payout)
    {
        uint256 walletBefore = USDC.balanceOf(users.maker2);
        vm.startPrank(users.maker2);
        perp.adjustMaker(adjustMakerParams(oldId, move.marginDelta, -int128(old.liquidity)));
        assertEq(perp.positionOwner(oldId), address(0), "reference must fully close");
        assertEq(perp.positions(oldId), Position(toBalanceDelta(0, 0), 0, 0));
        // Reinvest the actual close payout, without minting collateral or deriving the oracle from moveMaker.
        payout = uint256(int256(USDC.balanceOf(users.maker2)) - int256(walletBefore) + move.marginDelta).toUint128();
        newId = perp.openMaker(makerParams(users.maker2, payout, move.tickLower, move.tickUpper, move.liquidity));
        vm.stopPrank();
    }

    function _exitRateLimit() internal view returns (ExitRateLimit memory limit) {
        (limit.capacity, limit.available, limit.refillPerSecond, limit.lastUpdated) = controller.rateLimit();
    }

    function _poolMoveState(
        OpenMakerParams memory old,
        MoveMakerParams memory move,
        uint256 newId
    )
        internal
        view
        returns (bytes32 state)
    {
        int24[4] memory ticks = [old.tickLower, old.tickUpper, move.tickLower, move.tickUpper];
        for (uint256 i; i < ticks.length; ++i) {
            (uint128 gross, int128 net, uint256 fee0, uint256 fee1) =
                StateLibrary.getTickInfo(POOL_MANAGER, perp.poolId(), ticks[i]);
            int16 word = int16((ticks[i] / TICK_SPACING) >> 8);
            state = keccak256(
                abi.encode(state, gross, net, fee0, fee1, StateLibrary.getTickBitmap(POOL_MANAGER, perp.poolId(), word))
            );
        }
        (uint128 oldLiquidity, uint256 oldFee0, uint256 oldFee1) = StateLibrary.getPositionInfo(
            POOL_MANAGER, perp.poolId(), address(perp), old.tickLower, old.tickUpper, bytes32(move.posId)
        );
        (uint128 newLiquidity, uint256 newFee0, uint256 newFee1) = StateLibrary.getPositionInfo(
            POOL_MANAGER, perp.poolId(), address(perp), move.tickLower, move.tickUpper, bytes32(newId)
        );
        assertEq(oldLiquidity, 0, "move or close clears the old salted range");
        assertEq(newLiquidity, move.liquidity, "destination salted record matches the maker");
        return keccak256(abi.encode(state, oldLiquidity, oldFee0, oldFee1, newLiquidity, newFee0, newFee1));
    }
}
