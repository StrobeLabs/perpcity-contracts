// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PublishedPositionState} from "../../utils/PublishedPositionState.sol";
import {Vm} from "forge-std/Vm.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatMarginRatios, SettableMarginRatios, WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {FeeAmts} from "../../utils/Types.sol";

contract AdjustMakerTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public maker1PosId;
    uint256 public maker2PosId;
    Position public maker1PosBefore;
    Position public maker2PosBefore;
    Maker public maker1DetailsBefore;

    uint128 public totalMarginBefore;
    uint128 public longCapBefore;
    uint128 public shortCapBefore;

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
        maker1PosBefore = position(perp, maker1PosId);
        maker1DetailsBefore = makerDetails(perp, maker1PosId);

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        maker2PosId = perp.openMaker(maker2Params);
        vm.stopPrank();
        maker2PosBefore = position(perp, maker2PosId);
        totalMarginBefore = perp.solvencyState().totalMargin;
        Capacity memory capBefore = perp.capacity();
        longCapBefore = capBefore.long;
        shortCapBefore = capBefore.short;
    }

    function test_adjustMaker_AddMargin() public {
        int128 marginDelta = 50e6; // add $50 of margin

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: marginDelta,
            liquidityDelta: 0,
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });

        deal(USDC, MAKER_1_HOLDER, uint128(marginDelta));
        uint256 maker1HolderBalanceBefore = USDC.balanceOf(MAKER_1_HOLDER);

        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(adjustMaker1Params);
        vm.stopPrank();

        Position memory maker1After = position(perp, maker1PosId);
        assertEq(maker1After.margin, maker1PosBefore.margin + uint128(marginDelta)); // no time passed, 0 funding & fees
        uint128 totalMarginAfter = perp.solvencyState().totalMargin;
        assertEq(totalMarginAfter, totalMarginBefore + uint128(marginDelta));

        assertEq(USDC.balanceOf(MAKER_1_HOLDER), maker1HolderBalanceBefore - marginDelta.abs());
    }

    function test_adjustMaker_RemoveMargin() public {
        int128 marginDelta = -1e6; // remove $1 of margin

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: marginDelta,
            liquidityDelta: 0,
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });

        uint256 maker1HolderBalanceBefore = USDC.balanceOf(MAKER_1_HOLDER);

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);

        Position memory maker1After = position(perp, maker1PosId);
        assertEq(maker1After.margin, maker1PosBefore.margin - marginDelta.abs()); // no time passed, 0 funding & fees
        uint128 totalMarginAfter = perp.solvencyState().totalMargin;
        assertEq(totalMarginAfter, totalMarginBefore - marginDelta.abs());

        assertEq(USDC.balanceOf(MAKER_1_HOLDER), maker1HolderBalanceBefore + marginDelta.abs());
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenRemovingMarginBelowInitial() public {
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId, marginDelta: -5e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_AddLiquidity() public {
        int128 liquidityDelta = 1000;

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: liquidityDelta,
            amt0Limit: MAX_AMT0_IN,
            amt1Limit: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);

        Position memory maker1PosAfter = position(perp, maker1PosId);
        assertLt(maker1PosAfter.delta.amount0(), maker1PosBefore.delta.amount0());
        assertLt(maker1PosAfter.delta.amount1(), maker1PosBefore.delta.amount1());

        Maker memory maker1DetailsAfter = makerDetails(perp, maker1PosId);
        assertEq(maker1DetailsAfter.liquidity, maker1DetailsBefore.liquidity + uint128(liquidityDelta));

        Capacity memory capAfter = perp.capacity();
        uint128 longCapAfter = capAfter.long;
        uint128 shortCapAfter = capAfter.short;
        assertGt(longCapAfter, longCapBefore);
        assertGt(shortCapAfter, shortCapBefore);
        assertGt(makerCapacity(perp, maker1DetailsAfter).long, makerCapacity(perp, maker1DetailsBefore).long);
        assertGt(makerCapacity(perp, maker1DetailsAfter).short, makerCapacity(perp, maker1DetailsBefore).short);
    }

    function test_adjustMaker_Reverts_ZeroCapacity() public {
        // dust liquidity addition whose capacity increment floors to zero on both sides
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: 300,
            amt0Limit: MAX_AMT0_IN,
            amt1Limit: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.ZeroCapacity.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_AddLiquidity_MinimalCapacity() public {
        // smallest addition whose capacity increment rounds to 1 on both sides
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: 400,
            amt0Limit: MAX_AMT0_IN,
            amt1Limit: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);

        Maker memory maker1DetailsAfter = makerDetails(perp, maker1PosId);
        assertGt(makerCapacity(perp, maker1DetailsAfter).long, makerCapacity(perp, maker1DetailsBefore).long);
        assertGt(makerCapacity(perp, maker1DetailsAfter).short, makerCapacity(perp, maker1DetailsBefore).short);

        Capacity memory capAfter = perp.capacity();
        assertGt(capAfter.long, longCapBefore);
        assertGt(capAfter.short, shortCapBefore);
    }

    function test_adjustMaker_CapacityRoundTripConserved() public {
        Capacity memory capBefore = perp.capacity();
        Maker memory makerBefore = makerDetails(perp, maker1PosId);

        for (uint256 i = 0; i < 10; i++) {
            vm.startPrank(MAKER_1_HOLDER);
            perp.adjustMaker(
                AdjustMakerParams({
                    posId: maker1PosId,
                    marginDelta: 0,
                    liquidityDelta: -1000,
                    amt0Limit: MIN_AMT0_OUT,
                    amt1Limit: MIN_AMT1_OUT,
                    deadline: EXPIRE_AFTER
                })
            );
            perp.adjustMaker(
                AdjustMakerParams({
                    posId: maker1PosId,
                    marginDelta: 0,
                    liquidityDelta: 1000,
                    amt0Limit: MAX_AMT0_IN,
                    amt1Limit: MAX_AMT1_IN,
                    deadline: EXPIRE_AFTER
                })
            );
            vm.stopPrank();
        }

        Capacity memory capAfter = perp.capacity();
        Maker memory makerAfter = makerDetails(perp, maker1PosId);
        assertEq(makerAfter.liquidity, makerBefore.liquidity);
        assertEq(
            makerCapacity(perp, makerAfter).long, makerCapacity(perp, makerBefore).long, "maker long capacity conserved"
        );
        assertEq(
            makerCapacity(perp, makerAfter).short,
            makerCapacity(perp, makerBefore).short,
            "maker short capacity conserved"
        );
        assertEq(capAfter.long, capBefore.long, "global long capacity conserved");
        assertEq(capAfter.short, capBefore.short, "global short capacity conserved");
    }

    /// @dev Splitting a removal into many partial removals must remove (within one atom of) the
    /// same capacity as a single removal of the total, instead of one extra atom per split.
    function test_adjustMaker_SplitRemovalsMatchSingleRemoval() public {
        // remove 10_000 liquidity in ten slices from maker1
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(MAKER_1_HOLDER);
            perp.adjustMaker(
                AdjustMakerParams({
                    posId: maker1PosId,
                    marginDelta: 0,
                    liquidityDelta: -1000,
                    amt0Limit: MIN_AMT0_OUT,
                    amt1Limit: MIN_AMT1_OUT,
                    deadline: EXPIRE_AFTER
                })
            );
        }
        Maker memory sliced = makerDetails(perp, maker1PosId);

        // maker2 removes the same total in one call; scale expectation via its own proration
        Maker memory maker2Before = makerDetails(perp, maker2PosId);
        vm.prank(MAKER_2_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker2PosId,
                marginDelta: 0,
                liquidityDelta: -10000,
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
        Maker memory single = makerDetails(perp, maker2PosId);

        // both makers lost the same liquidity fraction of their own capacity within one atom:
        // sliced maker keeps at least the floor of its prorated share, same as the single removal
        uint256 slicedExpected =
            uint256(makerCapacity(perp, maker1DetailsBefore).long) * sliced.liquidity / maker1DetailsBefore.liquidity;
        assertApproxEqAbs(makerCapacity(perp, sliced).long, slicedExpected, 1, "sliced removals track exact proration");
        uint256 singleExpected =
            uint256(makerCapacity(perp, maker2Before).long) * single.liquidity / maker2Before.liquidity;
        assertApproxEqAbs(makerCapacity(perp, single).long, singleExpected, 1, "single removal tracks exact proration");
    }

    function test_adjustMaker_RemoveLiquidity() public {
        int128 liquidityDelta = -1000;

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: liquidityDelta,
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);

        Position memory maker1PosAfter = position(perp, maker1PosId);
        assertGt(maker1PosAfter.delta.amount0(), maker1PosBefore.delta.amount0());
        assertGt(maker1PosAfter.delta.amount1(), maker1PosBefore.delta.amount1());

        Maker memory maker1DetailsAfter = makerDetails(perp, maker1PosId);
        assertEq(maker1DetailsAfter.liquidity, maker1DetailsBefore.liquidity - liquidityDelta.abs());

        Capacity memory capAfter = perp.capacity();
        uint128 longCapAfter = capAfter.long;
        uint128 shortCapAfter = capAfter.short;
        assertLt(longCapAfter, longCapBefore);
        assertLt(shortCapAfter, shortCapBefore);
        assertLt(makerCapacity(perp, maker1DetailsAfter).long, makerCapacity(perp, maker1DetailsBefore).long);
        assertLt(makerCapacity(perp, maker1DetailsAfter).short, makerCapacity(perp, maker1DetailsBefore).short);
    }

    function test_adjustMaker_CollectLpFees() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        Position memory taker1Pos = position(perp, taker1PosId);
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees(0, PricePair(0, 0), PricePair(0, 0));
        FeeAmts memory taker1FeeAmts = feeAmts(taker1Pos, creatorFee, insuranceFee, lpFee);

        int128 addedMargin = 1000e6;
        deal(USDC, MAKER_1_HOLDER, addedMargin.toUint256());
        vm.prank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), addedMargin.toUint256());

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: addedMargin,
            liquidityDelta: 0,
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);

        deal(USDC, MAKER_2_HOLDER, addedMargin.toUint256());
        vm.prank(MAKER_2_HOLDER);
        USDC.safeApprove(address(perp), addedMargin.toUint256());

        AdjustMakerParams memory adjustMaker2Params = AdjustMakerParams({
            posId: maker2PosId,
            marginDelta: addedMargin,
            liquidityDelta: 0,
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_2_HOLDER);
        perp.adjustMaker(adjustMaker2Params);

        Position memory maker1PosAfter = position(perp, maker1PosId);
        Position memory maker2PosAfter = position(perp, maker2PosId);
        uint256 combinedMarginBeforeWithLpFee =
            maker1PosBefore.margin + maker2PosBefore.margin + uint256(uint128(addedMargin)) * 2 + taker1FeeAmts.lpFee;
        uint256 combinedMarginAfter = maker1PosAfter.margin + maker2PosAfter.margin;
        assertTrue(
            combinedMarginAfter == combinedMarginBeforeWithLpFee
                || combinedMarginAfter == combinedMarginBeforeWithLpFee - 1
        );
    }

    /// @dev Opens a maker at exactly the MIN_OPENING_MARGIN floor with dust liquidity, gives it
    /// perp inventory via a taker trade, then accrues funding against it so its settled margin
    /// erodes just below the floor (~4.93e6 with these constants).
    function _openFloorMakerAndErode() internal returns (uint256 maker3PosId) {
        OpenMakerParams memory maker3Params = maker2Params;
        maker3Params.liquidity = 3000000;
        maker3Params.margin = MIN_OPENING_MARGIN.toUint128();
        deal(USDC, MAKER_2_OPENER, maker3Params.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), maker3Params.margin);
        maker3PosId = perp.openMaker(maker3Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();
    }

    /// @dev Conversions re-enter the taker book, so they must meet the same opening floor as
    /// openTaker. Pre-fix, a maker whose settled margin was fee-eroded below MIN_OPENING_MARGIN
    /// could still convert on full removal, leaving sub-floor taker dust that consumes OI
    /// capacity while being uneconomic to liquidate or backstop.
    function test_adjustMaker_ConvertToTaker_Reverts_MarginTooLow() public {
        uint256 maker3PosId = _openFloorMakerAndErode();

        AdjustMakerParams memory exitParams = AdjustMakerParams({
            posId: maker3PosId,
            marginDelta: 0,
            liquidityDelta: -3000000,
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(MAKER_2_HOLDER);
        perp.adjustMaker(exitParams);
    }

    /// @dev A positive marginDelta in the same conversion call lifts settled margin past the
    /// floor, so the maker is never stuck: top up and convert in one transaction.
    function test_adjustMaker_ConvertToTaker_MarginTopUpMeetsFloor() public {
        uint256 maker3PosId = _openFloorMakerAndErode();

        int128 topUp = 10e6;
        deal(USDC, MAKER_2_HOLDER, uint128(topUp));
        vm.startPrank(MAKER_2_HOLDER);
        USDC.safeApprove(address(perp), uint128(topUp));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker3PosId,
                marginDelta: topUp,
                liquidityDelta: -3000000,
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        Position memory converted = position(perp, maker3PosId);
        Maker memory makerAfter = makerDetails(perp, maker3PosId);
        assertEq(makerAfter.liquidity, 0);
        assertNotEq(converted.delta.amount0(), 0);
        assertGe(converted.margin, MIN_OPENING_MARGIN);
    }

    function test_adjustMaker_ConvertToTaker() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        OpenInterest memory oiBefore = perp.openInterest();

        skip(1 minutes); // ensure cumulatives are non-zero

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: -MAKER_1_LIQUIDITY.toInt128(),
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, maker1PosId);
        vm.recordLogs();
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
        Vm.Log[] memory publishedLogs = vm.getRecordedLogs();
        PublishedPositionState.check(perp, maker1PosId, publishedBefore, publishedLogs);

        Position memory convertedPosAfter = position(perp, maker1PosId);
        Maker memory convertedMakerDetailsAfter = makerDetails(perp, maker1PosId);
        Taker memory convertedTakerDetailsAfter = takerDetails(perp, maker1PosId);

        assertNotEq(convertedPosAfter.delta.amount1(), 0);
        assertEq(convertedMakerDetailsAfter.liquidity, 0);
        Cumulatives memory cumls = cumulatives(perp);
        assertNotEq(cumls.longUtilPaymentsX96, 0);
        assertEq(convertedTakerDetailsAfter.lastLongUtilPaymentsX96, cumls.longUtilPaymentsX96);
        assertEq(convertedTakerDetailsAfter.lastShortUtilPaymentsX96, cumls.shortUtilPaymentsX96);

        OpenInterest memory oiAfter = perp.openInterest();
        Capacity memory capAfter = perp.capacity();

        assertEq(oiAfter.long, oiBefore.long);
        assertGt(oiAfter.short, oiBefore.short);
        assertLt(capAfter.long, longCapBefore);
        assertLt(capAfter.short, shortCapBefore);
    }

    /// @dev Exit-DoS regression: a full exit with a residual perp long can have negative cash
    /// equity (margin + amount1 < 0) while being solvent and healthy at taker initial margin once
    /// the perp leg is valued. Pre-fix, adjustMaker folded the quote leg into margin and reverted
    /// NegativeMargin before valPnl ever saw amount0, forcing the maker to prepay the quote debt.
    function test_adjustMaker_ConvertToTaker_SolventDespiteNegativeQuoteLeg() public {
        // extra maker so capacity outlives maker1's exit while short OI is outstanding
        OpenMakerParams memory maker3Params = maker2Params;
        maker3Params.liquidity = 300000000;
        maker3Params.margin = 500e6;
        deal(USDC, MAKER_2_OPENER, maker3Params.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), maker3Params.margin);
        perp.openMaker(maker3Params);
        vm.stopPrank();

        // taker sells down through maker1's range: maker1 accumulates perps and owes quote
        deal(USDC, TAKER_1_OPENER, 30e6);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), 30e6);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: 30e6,
                perpDelta: -2.2e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-2.2e6),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        // full exit, withdrawing margin so the remaining cash cannot cover the quote debt
        AdjustMakerParams memory exitParams = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: -85e6,
            liquidityDelta: -MAKER_1_LIQUIDITY.toInt128(),
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(exitParams);

        Position memory converted = position(perp, maker1PosId);
        assertGt(converted.delta.amount0(), 0, "residual perp long");
        assertLt(converted.delta.amount1(), 0, "quote leg preserved in the taker delta");
        // cash-only equity is negative: the pre-fix fold-and-gate reverted NegativeMargin here
        assertLt(int256(uint256(converted.margin)) + converted.delta.amount1(), 0);
        assertEq(makerDetails(perp, maker1PosId).liquidity, 0);
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenConversionBelowTakerInitial() public {
        modules.marginRatios = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 10e6, 0.05e6, 0.02e6);
        Perp conversionPerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("conversion"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(conversionPerp), MAKER_1_MARGIN);
        uint256 makerPosId = conversionPerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(conversionPerp), MAKER_2_MARGIN);
        conversionPerp.openMaker(maker2Params);
        vm.stopPrank();

        taker1Params.margin = 500e6;
        deal(USDC, TAKER_1_OPENER, taker1Params.margin);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(conversionPerp), taker1Params.margin);
        conversionPerp.openTaker(taker1Params);
        vm.stopPrank();

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: makerPosId,
            marginDelta: 0,
            liquidityDelta: -MAKER_1_LIQUIDITY.toInt128(),
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        conversionPerp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_CannotCreateBadDebt() public {
        updateBeacon(INITIAL_INDEX * 3 / 2); // update beacon to higher index
        perp.touch();
        skip(1 days);

        // open a long to receive funding
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        skip(2 weeks); // enough time to accrue more funding than the position's margin

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: -MAKER_1_LIQUIDITY.toInt128(),
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_1_HOLDER);
        vm.expectRevert();
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_DeadlineExpired() public {
        AdjustMakerParams memory params = AdjustMakerParams({
            posId: maker1PosId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: 0
        });
        vm.expectRevert(Errors.DeadlineExpired.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(params);
        assertEq(perp.positionOwner(maker1PosId), MAKER_1_HOLDER);
    }

    function test_adjustMaker_DeadlineEqualsBlockTimestamp() public {
        AdjustMakerParams memory params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: 0,
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: uint64(block.timestamp)
        });
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(params);
        assertEq(perp.positionOwner(maker1PosId), MAKER_1_HOLDER);
    }

    function test_adjustMaker_Reverts_UnauthorizedCaller() public {
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_NonMakerPosition() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        AdjustMakerParams memory adjustMakerParams = AdjustMakerParams({
            posId: takerPosId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.NonMakerPosition.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustMaker(adjustMakerParams);
    }

    function test_adjustMaker_Reverts_MaxAmtExceeded() public {
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId, marginDelta: 0, liquidityDelta: 1, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_MinAmtUnmet() public {
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: -1,
            amt0Limit: type(uint256).max,
            amt1Limit: type(uint256).max,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MinAmtUnmet.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_MarginTooLow() public {
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: MIN_OPENING_MARGIN.toInt128() - MAKER_1_MARGIN.toInt128() - 1,
            liquidityDelta: 0,
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_OnAdjust() public {
        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            liquidityDelta: MAKER_1_LIQUIDITY.toInt128(),
            amt0Limit: MAX_AMT0_IN,
            amt1Limit: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenDustLiquidityLeavesResidualExposure() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: -94e6,
            liquidityDelta: -MAKER_1_LIQUIDITY.toInt128() + 1,
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
    }

    function test_adjustMaker_RemoveWithinPhysicalCapacity_Long() public {
        uint128 longCap = perp.capacity().long;
        taker1Params.perpDelta = longCap.toInt256() * 3 / 5;

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        // add margin so that liquidity withdrawal doesn't push maker margin ratio too low
        int128 addedMargin = 1000e6;
        deal(USDC, MAKER_1_HOLDER, addedMargin.toUint256());
        vm.prank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), addedMargin.toUint256());

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: addedMargin,
            liquidityDelta: -MAKER_1_LIQUIDITY.toInt128() + 1,
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
        assertEq(perp.makerDetails(maker1PosId).liquidity, 1);
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(longClose, perp.openInterest().long);
        assertGe(shortClose, perp.openInterest().short);
    }

    function test_adjustMaker_RemoveWithinPhysicalCapacity_Short() public {
        uint128 shortCap = perp.capacity().short;
        taker2Params.perpDelta = -shortCap.toInt256() * 3 / 5;

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        perp.openTaker(taker2Params);
        vm.stopPrank();

        // add margin so that liquidity withdrawal doesn't push maker margin ratio too low
        int128 addedMargin = 1000e6;
        deal(USDC, MAKER_1_HOLDER, addedMargin.toUint256());
        vm.prank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), addedMargin.toUint256());

        AdjustMakerParams memory adjustMaker1Params = AdjustMakerParams({
            posId: maker1PosId,
            marginDelta: addedMargin,
            liquidityDelta: -MAKER_1_LIQUIDITY.toInt128() + 1,
            amt0Limit: MIN_AMT0_OUT,
            amt1Limit: MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(adjustMaker1Params);
        assertEq(perp.makerDetails(maker1PosId).liquidity, 1);
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(longClose, perp.openInterest().long);
        assertGe(shortClose, perp.openInterest().short);
    }

    function test_adjustMaker_RevertWhen_SoleMakerFullExitLeavesRoundingDust() public {
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                "soleMakerDust",
                openWithdrawalConfig()
            )
        );
        address holder = makeAddr("soleMaker");
        deal(USDC, holder, 400e6);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), 400e6);
        uint256 posId =
            perp.openMaker(OpenMakerParams(holder, 400e6, 38700, 39540, 335e6, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER));
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.adjustMaker(AdjustMakerParams(posId, 0, -int128(335e6), 0, 0, EXPIRE_AFTER));
        vm.stopPrank();
    }

    uint256 internal dustNonce;

    function test_adjustMaker_FullExitConvertsRoundingDustToTaker() public {
        createDustMarket("dustConversion");
        openDustMaker(400e6, 36870, 40950, 70e6);
        (uint256 posId, address holder) = openDustMaker(400e6, 38700, 39540, 335e6);

        vm.prank(holder);
        perp.adjustMaker(fullExitParams(posId, 335e6, 0));

        Position memory pos = position(perp, posId);
        assertEq(perp.positionOwner(posId), holder, "position survives the full exit");
        assertEq(makerDetails(perp, posId).liquidity, 0);
        assertEq(pos.delta.amount0(), -1, "rounding dust left as a short");
        assertEq(pos.delta.amount1(), -1);
        assertEq(pos.margin, 400e6, "margin stays in the converted taker");
        assertEq(perp.openInterest().short, 1);
        assertEq(perp.openInterest().long, 0);
    }

    function test_adjustMaker_FullExitReleasesMarginInTwoSteps() public {
        createDustMarket("twoStepExit");
        openDustMaker(400e6, 36870, 40950, 70e6);
        (uint256 posId, address holder) = openDustMaker(400e6, 38700, 39540, 335e6);

        vm.prank(holder);
        vm.expectRevert(Errors.MarginTooLow.selector);
        perp.adjustMaker(fullExitParams(posId, 335e6, -400e6));

        vm.prank(holder);
        perp.adjustMaker(fullExitParams(posId, 335e6, -395e6));
        assertEq(USDC.balanceOf(holder), 395e6);
        assertEq(position(perp, posId).margin, MIN_OPENING_MARGIN);

        int128 dust = position(perp, posId).delta.amount0();
        vm.prank(holder);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: -int256(dust),
                amt1Limit: type(uint256).max,
                maxTotalFee: type(uint256).max,
                reduceOnly: true,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(posId), address(0), "dust close deletes the position");
        assertLt(USDC.balanceOf(holder), 400e6);
        assertGe(USDC.balanceOf(holder), 400e6 - 100, "dust costs only rounding");
    }

    function createDustMarket(bytes32 salt) internal {
        Modules memory m = modules;
        m.marginRatios = new SettableMarginRatios();
        m.priceImpact = new WidePriceImpact();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
    }

    function openDustMaker(uint128 margin, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 posId, address holder)
    {
        holder = address(uint160(0xA0A0000 + ++dustNonce));
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function fullExitParams(uint256 posId, uint128 liquidity, int128 marginDelta)
        internal
        pure
        returns (AdjustMakerParams memory)
    {
        return AdjustMakerParams({
            posId: posId,
            marginDelta: marginDelta,
            liquidityDelta: -int128(liquidity),
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });
    }
}
