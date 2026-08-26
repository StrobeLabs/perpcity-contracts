// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @dev Tests for the physical close-capacity ledger: crosswise classification of maker liquidity at the
/// current AMM price, exact swap rotation, live-contribution debits on removal, and the both-sided close
/// coverage check that stops wrong-direction capacity replacement.
contract PhysicalCapacityTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    // replacement maker entirely above the AMM price (~$52.46 - ~$60.03): supplies stored long capacity
    // but zero long-close depth
    int24 public constant ABOVE_TICK_LOWER = 39600;
    int24 public constant ABOVE_TICK_UPPER = 40950;
    uint128 public constant ABOVE_LIQUIDITY = 100000000;

    // replacement maker entirely below the AMM price (~$39.92 - ~$47.93)
    int24 public constant BELOW_TICK_LOWER = 36870;
    int24 public constant BELOW_TICK_UPPER = 38700;
    uint128 public constant BELOW_LIQUIDITY = 100000000;

    uint128 public constant REPLACEMENT_MARGIN = 100e6;

    Perp public perp;
    uint256 public maker1PosId;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        maker1PosId = perp.openMaker(maker1Params);
        vm.stopPrank();
    }

    /* HELPERS */

    function openMakerAt(address holder, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 posId)
    {
        OpenMakerParams memory params = OpenMakerParams({
            holder: holder,
            margin: REPLACEMENT_MARGIN,
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            maxAmt0In: MAX_AMT0_IN,
            maxAmt1In: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });
        deal(USDC, holder, REPLACEMENT_MARGIN);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), REPLACEMENT_MARGIN);
        posId = perp.openMaker(params);
        vm.stopPrank();
    }

    function openTaker1Long() internal returns (uint256 posId) {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        posId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function fullyRemoveMaker1() internal {
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: 0,
                liquidityDelta: -MAKER_1_LIQUIDITY.toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
    }

    /// @dev Mirror of PerpLogic.getAmount0X64 so tests can independently price a range's live contribution.
    function getAmount0X64(uint160 sqrtPriceAX96, uint160 sqrtPriceBX96, uint128 liquidity)
        internal
        pure
        returns (uint256)
    {
        uint256 intermediate = (uint256(liquidity) << 96).fullMulDiv(sqrtPriceBX96 - sqrtPriceAX96, sqrtPriceBX96);
        return intermediate.fullMulDiv(1 << 64, sqrtPriceAX96);
    }

    /* CLASSIFICATION */

    function test_openMaker_MapsCapacityComponentsCrosswise() public view {
        Maker memory maker1 = makerDetails(perp, maker1PosId);
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();

        // a straddling range: perp room below the AMM price (stored short side) backs long closes, and perp
        // held above it (stored long side) backs short closes
        assertGt(longClose, 0);
        assertGt(shortClose, 0);
        assertEq(longClose, maker1.capacity.short);
        assertEq(shortClose, maker1.capacity.long);
    }

    function test_openMaker_RangeBelowAmm_AddsOnlyLongCloseCapacity() public {
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        uint256 posId = openMakerAt(MAKER_2_HOLDER, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);

        Maker memory belowMaker = makerDetails(perp, posId);
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(shortCloseAfter, shortCloseBefore);
        // the ledger carries full X64 precision while stored capacity floors per maker, so the whole-atom
        // views may differ by one atom of remainder interplay
        assertApproxEqAbs(longCloseAfter - longCloseBefore, belowMaker.capacity.short, 1);
        assertEq(belowMaker.capacity.long, 0);
    }

    function test_openMaker_RangeAboveAmm_AddsOnlyShortCloseCapacity() public {
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        uint256 posId = openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        Maker memory aboveMaker = makerDetails(perp, posId);
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore);
        assertApproxEqAbs(shortCloseAfter - shortCloseBefore, aboveMaker.capacity.long, 1);
        assertEq(aboveMaker.capacity.short, 0);
    }

    /* SWAP ROTATION */

    function test_openTaker_Long_RotatesExactFilledAmount() public {
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        uint256 takerPosId = openTaker1Long();

        uint128 filled = TAKER_1_PERP_DELTA.abs().toUint128();
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore + filled);
        assertEq(shortCloseAfter, shortCloseBefore - filled);

        // a full close sells the same amount back, restoring both directions exactly
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: -TAKER_1_PERP_DELTA,
                amt1Limit: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        (uint128 longCloseClosed, uint128 shortCloseClosed) = perp.physicalCloseCapacity();
        assertEq(longCloseClosed, longCloseBefore);
        assertEq(shortCloseClosed, shortCloseBefore);
    }

    function test_openTaker_Short_RotatesExactFilledAmount() public {
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        uint256 takerPosId = perp.openTaker(taker2Params);
        vm.stopPrank();

        uint128 filled = TAKER_2_PERP_DELTA.abs().toUint128();
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore - filled);
        assertEq(shortCloseAfter, shortCloseBefore + filled);

        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: -TAKER_2_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        (uint128 longCloseClosed, uint128 shortCloseClosed) = perp.physicalCloseCapacity();
        assertEq(longCloseClosed, longCloseBefore);
        assertEq(shortCloseClosed, shortCloseBefore);
    }

    /* LIVE-CONTRIBUTION DEBITS */

    function test_adjustMaker_RemoveLiquidity_DebitsLiveContribution() public {
        // move the AMM price away from maker1's add price so the live contribution differs from the
        // stored add-time classification
        openTaker1Long();

        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(MAKER_1_TICK_LOWER);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(MAKER_1_TICK_UPPER);

        uint128 removedLiquidity = MAKER_1_LIQUIDITY / 2;
        uint256 aboveX64 = getAmount0X64(sqrtPrice, sqrtPu, removedLiquidity);
        uint256 belowX64 = getAmount0X64(sqrtPl, sqrtPrice, removedLiquidity);

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: 0,
                liquidityDelta: -removedLiquidity.toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertApproxEqAbs(longCloseBefore - longCloseAfter, belowX64 >> 64, 1);
        assertApproxEqAbs(shortCloseBefore - shortCloseAfter, aboveX64 >> 64, 1);
    }

    /* CLOSE COVERAGE */

    function test_adjustMaker_Reverts_WrongDirectionReplacement() public {
        openTaker1Long();

        // the above-range maker replaces maker1's stored long capacity, so the stored utilization check
        // alone would admit the removal; its liquidity is unreachable by the long-closing sell
        openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);
        Capacity memory cap = perp.capacity();
        Maker memory maker1 = makerDetails(perp, maker1PosId);
        assertGe(cap.long - maker1.capacity.long, perp.openInterest().long);

        vm.expectRevert(LongCloseCapacityExceeded.selector);
        fullyRemoveMaker1();
    }

    function test_adjustMaker_CorrectDirectionReplacement_AllowsRemovalAndFullClose() public {
        uint256 takerPosId = openTaker1Long();

        // maker2 straddles the AMM price, so it supplies real long-close depth below it
        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        perp.openMaker(maker2Params);
        vm.stopPrank();

        fullyRemoveMaker1();

        // maker1 kept its residual short exposure as a converted taker
        assertEq(makerDetails(perp, maker1PosId).liquidity, 0);
        assertGt(perp.openInterest().short, 0);

        // the long can still close in full against the replacement depth
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: -TAKER_1_PERP_DELTA,
                amt1Limit: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(takerPosId), address(0));
        assertEq(perp.openInterest().long, 0);
    }

    function test_openTaker_Reverts_WhenShortConsumesLongCloseDepth() public {
        openTaker1Long();

        // reinforce with a same-range maker, then remove most of maker1: its live below-price contribution
        // (grown by the taker's buy) leaves with it while its stored short capacity debits at the add-time
        // classification, so the stored bound ends looser than the physical one
        openMakerAt(MAKER_2_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 3 * MAKER_1_LIQUIDITY / 4);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: 0,
                liquidityDelta: -(9 * MAKER_1_LIQUIDITY / 10).toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        (uint128 longClose,) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        uint256 physicalBound = longClose - oi.long;
        uint256 storedBound = cap.short - oi.short;
        assertGt(storedBound, physicalBound);

        // a short sized between the two bounds passes the stored utilization check but would consume
        // long-close depth reserved for the outstanding long
        uint128 shortAmount = (physicalBound + (storedBound - physicalBound) / 2).toUint128();
        OpenTakerParams memory params = OpenTakerParams({
            holder: TAKER_2_HOLDER,
            margin: 30e6,
            perpDelta: -shortAmount.toInt256(),
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });
        deal(USDC, TAKER_2_OPENER, params.margin);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), params.margin);
        vm.expectRevert(LongCloseCapacityExceeded.selector);
        perp.openTaker(params);
        vm.stopPrank();
    }

    function test_liquidateMaker_Reverts_WhenStrandingTakerOi() public {
        openTaker1Long();
        openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        // drain maker1 into liquidation territory via funding after an index jump
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        // removing maker1's liquidity would strand the outstanding long even though the stored
        // check passes against the above-range maker; the liquidation must leave the liquidity in
        // place (the position stays backstoppable instead)
        uint128 fullLiquidity = makerDetails(perp, maker1PosId).liquidity;
        vm.prank(LIQUIDATOR);
        vm.expectRevert(LongCloseCapacityExceeded.selector);
        perp.liquidateMaker(maker1PosId, LIQUIDATION_FEE_RECIPIENT, fullLiquidity);
    }
}
