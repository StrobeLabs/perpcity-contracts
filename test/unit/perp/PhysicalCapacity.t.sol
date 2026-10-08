// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedBeacon} from "../../mocks/Beacon.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {Funding} from "src/modules/Funding.sol";
import {Fees} from "src/modules/Fees.sol";
import {MarginRatios} from "src/modules/MarginRatios.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";

/// @dev Tests for the physical close-capacity ledger: crosswise classification of maker liquidity at the
/// current AMM price, exact swap rotation, live-contribution debits on removal, and the both-sided close
/// coverage check that stops wrong-direction capacity replacement.
contract PhysicalCapacityTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    // Above-price replacement (~$52.46 - ~$60.03): short-close depth only.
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

    /// @dev Model an accumulated rotation residue without coupling the test to a storage layout.
    /// This isolates the final-exit guard; it does not reproduce the swaps that create the residue.
    /// The market proxy reads its ERC-1967 implementation slot before the two capacity slots.
    function addPhysicalResidue(Perp p, uint256 longX64, uint256 shortX64) internal {
        vm.record();
        p.physicalCloseCapacity();
        (bytes32[] memory reads,) = vm.accesses(address(p));
        assertEq(reads.length, 3);
        assertEq(reads[0], ERC1967Utils.IMPLEMENTATION_SLOT);
        vm.store(address(p), reads[1], bytes32(uint256(vm.load(address(p), reads[1])) + longX64));
        vm.store(address(p), reads[2], bytes32(uint256(vm.load(address(p), reads[2])) + shortX64));
    }

    /// @dev Independent calculation of a range's live contribution.
    function getAmount0X64(uint160 sqrtPriceAX96, uint160 sqrtPriceBX96, uint128 liquidity)
        internal
        pure
        returns (uint256)
    {
        uint256 intermediate = (uint256(liquidity) << 96).fullMulDiv(sqrtPriceBX96 - sqrtPriceAX96, sqrtPriceBX96);
        return intermediate.fullMulDiv(1 << 64, sqrtPriceAX96);
    }

    function openMakerOn(Perp p, address opener, OpenMakerParams memory params) internal returns (uint256 posId) {
        deal(USDC, opener, params.margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(p), params.margin);
        posId = p.openMaker(params);
        vm.stopPrank();
    }

    function openTakerOn(Perp p, address opener, OpenTakerParams memory params) internal returns (uint256 posId) {
        deal(USDC, opener, params.margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(p), params.margin);
        posId = p.openTaker(params);
        vm.stopPrank();
    }

    /// @dev All PhysicalCapacityUpdated payloads emitted by the perp, in order, at full X64 precision.
    function physCapEvents(Perp p, Vm.Log[] memory logs) internal pure returns (PhysicalCapacity[] memory caps) {
        uint256 n;
        PhysicalCapacity[] memory tmp = new PhysicalCapacity[](logs.length);
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(p) && logs[i].topics[0] == IPerp.PhysicalCapacityUpdated.selector) {
                tmp[n++] = abi.decode(logs[i].data, (PhysicalCapacity));
            }
        }
        caps = new PhysicalCapacity[](n);
        for (uint256 i = 0; i < n; i++) {
            caps[i] = tmp[i];
        }
    }

    /* CLASSIFICATION */

    function test_openMaker_MapsCapacityComponentsCrosswise() public view {
        Maker memory maker1 = makerDetails(perp, maker1PosId);
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();

        // Below-price room backs long closes; above-price inventory backs short closes.
        assertGt(longClose, 0);
        assertGt(shortClose, 0);
        assertEq(longClose, rawCapacity(perp, maker1).short);
        assertEq(shortClose, rawCapacity(perp, maker1).long);
    }

    function test_openMaker_RangeBelowAmm_AddsOnlyLongCloseCapacity() public {
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        uint256 posId = openMakerAt(MAKER_2_HOLDER, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);

        Maker memory belowMaker = makerDetails(perp, posId);
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(shortCloseAfter, shortCloseBefore);
        // The ledger carries X64 precision; independently floored contributions can differ by one atom.
        assertApproxEqAbs(longCloseAfter - longCloseBefore, rawCapacity(perp, belowMaker).short, 1);
        assertEq(rawCapacity(perp, belowMaker).long, 0);
    }

    function test_openMaker_RangeAboveAmm_AddsOnlyShortCloseCapacity() public {
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        uint256 posId = openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        Maker memory aboveMaker = makerDetails(perp, posId);
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore);
        assertApproxEqAbs(shortCloseAfter - shortCloseBefore, rawCapacity(perp, aboveMaker).long, 1);
        assertEq(rawCapacity(perp, aboveMaker).short, 0);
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
                maxTotalFee: boundUSwapFee(-TAKER_1_PERP_DELTA),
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
                maxTotalFee: boundUSwapFee(-TAKER_2_PERP_DELTA),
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

    function test_adjustMaker_LastRemovalRejectsExistingOiBackedOnlyByResidue() public {
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            OpenTakerParams memory params = i == 0 ? taker1Params : taker2Params;
            openTakerOn(perp, i == 0 ? TAKER_1_OPENER : TAKER_2_OPENER, params);
            addPhysicalResidue(perp, uint256(1e6) << 64, uint256(1e6) << 64);

            vm.expectRevert(
                i == 0 ? Errors.LongCloseCapacityExceeded.selector : Errors.ShortCloseCapacityExceeded.selector
            );
            fullyRemoveMaker1();

            assertEq(perp.fundingState().makerLiquidity, MAKER_1_LIQUIDITY);
            perp.touch();
            assertTrue(vm.revertToStateAndDelete(state));
        }
    }

    function test_adjustMaker_LastRemovalRejectsConversionBackedOnlyByResidue() public {
        addPhysicalResidue(perp, 0, 1 << 64);
        FundingState memory beforeFunding = perp.fundingState();

        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        fullyRemoveMaker1();

        assertEq(perp.fundingState().makerLiquidity, beforeFunding.makerLiquidity);
        assertEq(makerDetails(perp, maker1PosId).liquidity, MAKER_1_LIQUIDITY);
        perp.touch();
        openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);
    }

    function test_liquidateMaker_LastRemovalRejectsConversionBackedOnlyByResidue() public {
        addPhysicalResidue(perp, 0, 1 << 64);
        updateBeacon(INITIAL_INDEX * 2);

        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.liquidateMaker(maker1PosId, LIQUIDATION_FEE_RECIPIENT, MAKER_1_LIQUIDITY);

        assertEq(perp.fundingState().makerLiquidity, MAKER_1_LIQUIDITY);
        assertEq(makerDetails(perp, maker1PosId).liquidity, MAKER_1_LIQUIDITY);
        perp.touch();
    }

    function test_adjustMaker_LastFlatRemovalClearsResidueAndAllowsRestart() public {
        Perp emptyPerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("terminal"),
                openWithdrawalConfig()
            )
        );
        OpenMakerParams memory params = maker1Params;
        params.tickLower = BELOW_TICK_LOWER;
        params.tickUpper = BELOW_TICK_UPPER;
        params.liquidity = BELOW_LIQUIDITY;
        params.holder = MAKER_1_HOLDER;
        uint256 posId = openMakerOn(emptyPerp, MAKER_1_OPENER, params);
        addPhysicalResidue(emptyPerp, (1 << 64) + 7, (2 << 64) + 9);

        vm.recordLogs();
        vm.prank(MAKER_1_HOLDER);
        emptyPerp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -BELOW_LIQUIDITY.toInt128(),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        PhysicalCapacity[] memory caps = physCapEvents(emptyPerp, vm.getRecordedLogs());
        assertEq(caps.length, 1);
        assertEq(caps[0].longCloseX64, 0);
        assertEq(caps[0].shortCloseX64, 0);

        (uint128 longClose, uint128 shortClose) = emptyPerp.physicalCloseCapacity();
        assertEq(longClose, 0);
        assertEq(shortClose, 0);
        assertEq(emptyPerp.positionOwner(posId), address(0));
        FundingState memory funding = emptyPerp.fundingState();
        assertEq(funding.makerLiquidity, 0);
        assertEq(funding.baseX96 + funding.inventoryX96, 0);
        emptyPerp.touch();
        openMakerOn(emptyPerp, MAKER_1_OPENER, maker1Params);
        assertEq(emptyPerp.fundingState().makerLiquidity, MAKER_1_LIQUIDITY);
    }

    function test_adjustMaker_Reverts_WrongDirectionReplacement() public {
        openTaker1Long();

        // Above-price liquidity cannot replace depth needed by a long-closing sell.
        openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);
        Maker memory maker1 = makerDetails(perp, maker1PosId);
        assertGt(rawCapacity(perp, maker1).short, 0);

        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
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
                maxTotalFee: boundUSwapFee(-TAKER_1_PERP_DELTA),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(takerPosId), address(0));
        assertEq(perp.openInterest().long, 0);
    }

    function test_openTaker_Reverts_WhenShortConsumesLongCloseDepth() public {
        openTaker1Long();

        // Leave some executable depth reserved for the outstanding long.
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
        uint256 physicalBound = longClose - oi.long;
        uint256 executionBound = longClose;
        assertGt(executionBound, physicalBound);

        // This short would consume depth reserved for the outstanding long's close.
        uint128 shortAmount = (physicalBound + (executionBound - physicalBound) / 2).toUint128();
        OpenTakerParams memory params = OpenTakerParams({
            holder: TAKER_2_HOLDER,
            margin: 30e6,
            perpDelta: -shortAmount.toInt256(),
            amt1Limit: 0,
            maxTotalFee: boundUSwapFee(-shortAmount.toInt256()),
            deadline: EXPIRE_AFTER
        });
        deal(USDC, TAKER_2_OPENER, params.margin);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), params.margin);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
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

        // Above-price liquidity cannot back the outstanding long's close. Backstop remains available.
        uint128 fullLiquidity = makerDetails(perp, maker1PosId).liquidity;
        vm.prank(LIQUIDATOR);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.liquidateMaker(maker1PosId, LIQUIDATION_FEE_RECIPIENT, fullLiquidity);
    }

    /* MAKER LIQUIDATION LIVENESS */

    function test_liquidateMaker_Succeeds_WithSurplusCloseDepth() public {
        openTaker1Long();

        // maker2 straddles the AMM price and supplies real long-close depth, unlike the above-range
        // replacement in the stranding test — the same drain then liquidates instead of reverting
        openMakerOn(perp, MAKER_2_OPENER, maker2Params);

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        uint128 fullLiquidity = makerDetails(perp, maker1PosId).liquidity;
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(maker1PosId, LIQUIDATION_FEE_RECIPIENT, fullLiquidity);

        assertEq(makerDetails(perp, maker1PosId).liquidity, 0);
        (uint128 longClose,) = perp.physicalCloseCapacity();
        assertGe(longClose, perp.openInterest().long);
    }

    function test_backstopMaker_InPlace_WhenLiquidationWouldStrand() public {
        openTaker1Long();
        openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        uint128 fullLiquidity = makerDetails(perp, maker1PosId).liquidity;
        vm.prank(LIQUIDATOR);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.liquidateMaker(maker1PosId, LIQUIDATION_FEE_RECIPIENT, fullLiquidity);

        // the in-place route stays open on the same state: the backstop restores health without
        // touching pool liquidity or either close-capacity direction
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();
        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopMaker(maker1PosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();

        assertEq(makerDetails(perp, maker1PosId).liquidity, fullLiquidity);
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore);
        assertEq(shortCloseAfter, shortCloseBefore);
        assertEq(perp.positionOwner(maker1PosId), BACKSTOP_RECIPIENT);
    }

    /* FORCED SWAP ROTATION */

    function test_liquidateTaker_RotatesExactFilledAmount() public {
        uint256 takerPosId = openTaker1Long();

        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();
        uint128 filled = TAKER_1_PERP_DELTA.abs().toUint128();

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, filled);

        // the forced close's sell rotates exactly like a voluntary one
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore - filled);
        assertEq(shortCloseAfter, shortCloseBefore + filled);
        assertEq(perp.openInterest().long, 0);
    }

    /* LEDGER ACCOUNTING */

    function test_swapRotation_PreservesCapacitySumExactly() public {
        vm.recordLogs();
        uint256 takerPosId = openTaker1Long();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: -TAKER_1_PERP_DELTA,
                amt1Limit: 0,
                maxTotalFee: boundUSwapFee(-TAKER_1_PERP_DELTA),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        PhysicalCapacity[] memory caps = physCapEvents(perp, vm.getRecordedLogs());
        assertEq(caps.length, 2);
        // rotation moves amounts between directions without creating or destroying capacity
        assertEq(
            caps[0].longCloseX64 + caps[0].shortCloseX64,
            caps[1].longCloseX64 + caps[1].shortCloseX64,
            "swap rotation changed the capacity sum"
        );
        // the emitted payload floors to exactly what the view reports
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        assertEq(caps[1].longCloseX64 >> 64, longClose);
        assertEq(caps[1].shortCloseX64 >> 64, shortClose);
    }

    function test_adjustMaker_AddRemoveRoundTrip_RestoresPhysicalCapacityExactly() public {
        // move the AMM off maker1's add price first so the round trip runs at a lived-in state
        vm.recordLogs();
        openTaker1Long();

        uint128 liquidityDelta = MAKER_1_LIQUIDITY / 10;
        int128 marginDelta = 50e6;
        deal(USDC, MAKER_1_HOLDER, uint128(marginDelta));
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: marginDelta,
                liquidityDelta: liquidityDelta.toInt128(),
                amt0Limit: MAX_AMT0_IN,
                amt1Limit: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: 0,
                liquidityDelta: -liquidityDelta.toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        // at an unchanged price the removal debits the exact values the addition credited, down to the
        // X64 remainders: the ledger returns to its pre-add state with no leak in either direction
        PhysicalCapacity[] memory caps = physCapEvents(perp, vm.getRecordedLogs());
        assertEq(caps.length, 3);
        assertEq(caps[2].longCloseX64, caps[0].longCloseX64, "long-close X64 leaked across the round trip");
        assertEq(caps[2].shortCloseX64, caps[0].shortCloseX64, "short-close X64 leaked across the round trip");
    }

    /* MARK INDEPENDENCE */

    function test_markAndIndexUpdates_DoNotChangePhysicalCapacity() public {
        openTaker1Long();
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 days);
        perp.touch();
        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();

        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore);
        assertEq(shortCloseAfter, shortCloseBefore);
    }

    /* END-TO-END CLOSEABILITY */

    /// @dev The ledger's promise made physical: with the price-impact band disabled, every outstanding
    /// position can close in full after maker churn and a mark move, with no Errors.InsufficientLiquidityToFill.
    function test_closeAllOi_PriceImpactDisabled_NeverInsufficientLiquidity() public {
        Modules memory wideModules = modules;
        wideModules.priceImpact = IPriceImpact(address(new WidePriceImpact()));
        Perp widePerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                wideModules,
                EMA_WINDOW,
                LATENCY,
                bytes32("wide"),
                openWithdrawalConfig()
            )
        );

        uint256 makerPosId = openMakerOn(widePerp, MAKER_1_OPENER, maker1Params);
        openMakerOn(widePerp, MAKER_2_OPENER, maker2Params);
        uint256 longPosId = openTakerOn(widePerp, TAKER_1_OPENER, taker1Params);
        uint256 shortPosId = openTakerOn(widePerp, TAKER_2_OPENER, taker2Params);

        // maker churn the coverage check admits, then a mark move that shifts nothing in the ledger
        vm.prank(MAKER_1_HOLDER);
        widePerp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId,
                marginDelta: 0,
                liquidityDelta: -(MAKER_1_LIQUIDITY / 2).toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
        updateBeacon(INITIAL_INDEX * 11 / 10);
        widePerp.touch();

        vm.prank(TAKER_1_HOLDER);
        widePerp.adjustTaker(
            AdjustTakerParams({
                posId: longPosId,
                marginDelta: 0,
                perpDelta: -TAKER_1_PERP_DELTA,
                amt1Limit: 0,
                maxTotalFee: boundUSwapFee(-TAKER_1_PERP_DELTA),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.prank(TAKER_2_HOLDER);
        widePerp.adjustTaker(
            AdjustTakerParams({
                posId: shortPosId,
                marginDelta: 0,
                perpDelta: -TAKER_2_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(-TAKER_2_PERP_DELTA),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        OpenInterest memory oi = widePerp.openInterest();
        assertEq(oi.long, 0);
        assertEq(oi.short, 0);
        assertEq(widePerp.positionOwner(longPosId), address(0));
        assertEq(widePerp.positionOwner(shortPosId), address(0));
    }

    /* SHORT-SIDE COVERAGE */

    /// @dev Leave some executable depth reserved for the outstanding short.
    function openShortCloseGap() internal returns (uint256 physicalBound, uint256 executionBound) {
        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        perp.openTaker(taker2Params);
        vm.stopPrank();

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

        (, uint128 shortClose) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        physicalBound = shortClose - oi.short;
        executionBound = shortClose;
        assertGt(executionBound, physicalBound);
    }

    function test_openTaker_Reverts_WhenLongConsumesShortCloseDepth() public {
        (uint256 physicalBound, uint256 executionBound) = openShortCloseGap();

        // This long would consume depth reserved for the outstanding short's close.
        uint128 longAmount = (physicalBound + (executionBound - physicalBound) / 4).toUint128();
        OpenTakerParams memory params = OpenTakerParams({
            holder: TAKER_1_HOLDER,
            margin: 30e6,
            perpDelta: longAmount.toInt256(),
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(longAmount.toInt256()),
            deadline: EXPIRE_AFTER
        });
        deal(USDC, TAKER_1_OPENER, params.margin);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), params.margin);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.openTaker(params);
        vm.stopPrank();
    }

    function test_adjustTaker_Reverts_WhenIncreaseConsumesShortCloseDepth() public {
        openShortCloseGap();
        uint256 takerPosId = openTaker1Long();

        (, uint128 shortClose) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        uint256 physicalBound = shortClose - oi.short;
        uint256 executionBound = shortClose;
        assertGt(executionBound, physicalBound);

        int256 increase = (physicalBound + (executionBound - physicalBound) / 4).toInt256();
        vm.prank(TAKER_1_HOLDER);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: increase,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(increase),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    /// @dev A converted taker still needs physical depth in its closing direction.
    function test_adjustMaker_ConvertToTaker_Reverts_WhenConvertedSideLacksCloseDepth() public {
        uint256 takerPosId = openTaker1Long();
        uint256 maker2PosId =
            openMakerAt(MAKER_2_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 3 * MAKER_1_LIQUIDITY / 4);
        openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        // leave only a sliver of maker1's below-price depth in the pool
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

        // the long closes: its sell is absorbed mostly by maker2, which now holds perp it must return as
        // a long taker if it withdraws
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: -TAKER_1_PERP_DELTA,
                amt1Limit: 0,
                maxTotalFee: boundUSwapFee(-TAKER_1_PERP_DELTA),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        // Removing maker2 would leave its converted long without closing depth.
        Maker memory maker2 = makerDetails(perp, maker2PosId);
        OpenInterest memory oi = perp.openInterest();
        assertEq(oi.long, 0);
        assertEq(oi.short, 0);

        vm.prank(MAKER_2_HOLDER);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker2PosId,
                marginDelta: 0,
                liquidityDelta: -maker2.liquidity.toInt128(),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
    }

    /* REMAINING SWAP PATHS */

    function test_adjustTaker_Increase_RotatesExactFilledAmount() public {
        uint256 takerPosId = openTaker1Long();
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        int256 increase = TAKER_1_PERP_DELTA / 2;
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: increase,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(increase),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        uint128 filled = increase.abs().toUint128();
        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore + filled);
        assertEq(shortCloseAfter, shortCloseBefore - filled);
    }

    function test_liquidateTaker_Partial_RotatesExactFilledAmount() public {
        // the LiquidateMaker/LiquidateTaker fixture: a second maker and an offsetting short keep the
        // drained long's equity small but positive, so a partial close improves its health
        openMakerOn(perp, MAKER_2_OPENER, maker2Params);
        uint256 takerPosId = openTaker1Long();
        openTakerOn(perp, TAKER_2_OPENER, taker2Params);

        updateBeacon(INITIAL_INDEX * 11 / 20);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();
        uint128 filled = TAKER_1_PERP_DELTA.abs().toUint128() / 10;

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, filled);

        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore - filled);
        assertEq(shortCloseAfter, shortCloseBefore + filled);
        assertEq(perp.openInterest().long, TAKER_1_PERP_DELTA.abs() - filled);
    }

    /* FULL REMOVAL */

    function test_adjustMaker_RemoveAllLiquidity_DebitsLiveContribution() public {
        // move the AMM off maker1's add price, and let maker2 supply the depth the removal must leave behind
        openTaker1Long();
        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        perp.openMaker(maker2Params);
        vm.stopPrank();

        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(MAKER_1_TICK_LOWER);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(MAKER_1_TICK_UPPER);
        uint256 aboveX64 = getAmount0X64(sqrtPrice, sqrtPu, MAKER_1_LIQUIDITY);
        uint256 belowX64 = getAmount0X64(sqrtPl, sqrtPrice, MAKER_1_LIQUIDITY);
        // The buy increased maker1's below-price contribution.
        assertGt(belowX64 >> 64, getAmount0X64(sqrtPl, uint160((INITIAL_INDEX * Q96).sqrt()), MAKER_1_LIQUIDITY) >> 64);

        fullyRemoveMaker1();

        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertApproxEqAbs(longCloseBefore - longCloseAfter, belowX64 >> 64, 1);
        assertApproxEqAbs(shortCloseBefore - shortCloseAfter, aboveX64 >> 64, 1);
    }

    /* CAPACITY SUM */

    function test_physicalCapacitySum_EqualsFullRangeAmount0OfMakerSet() public {
        uint256 belowPosId = openMakerAt(MAKER_2_HOLDER, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);
        uint256 abovePosId = openMakerAt(MAKER_2_HOLDER, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        uint256 fullRangeX64;
        uint256[3] memory posIds = [maker1PosId, belowPosId, abovePosId];
        for (uint256 i = 0; i < posIds.length; i++) {
            Maker memory maker = makerDetails(perp, posIds[i]);
            fullRangeX64 += getAmount0X64(
                TickMath.getSqrtPriceAtTick(maker.tickLower),
                TickMath.getSqrtPriceAtTick(maker.tickUpper),
                maker.liquidity
            );
        }

        // each range's two sides telescope to its full-range perp amount regardless of the price
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        assertApproxEqAbs(uint256(longClose) + shortClose, fullRangeX64 >> 64, 1);

        // swaps only move amounts between the sides
        uint256 takerPosId = openTaker1Long();
        (uint128 longCloseOpen, uint128 shortCloseOpen) = perp.physicalCloseCapacity();
        assertEq(uint256(longCloseOpen) + shortCloseOpen, uint256(longClose) + shortClose);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: -TAKER_1_PERP_DELTA,
                amt1Limit: 0,
                maxTotalFee: boundUSwapFee(-TAKER_1_PERP_DELTA),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        (uint128 longCloseClosed, uint128 shortCloseClosed) = perp.physicalCloseCapacity();
        assertEq(uint256(longCloseClosed) + shortCloseClosed, uint256(longClose) + shortClose);
    }

    /* CONFIGURATION INDEPENDENCE */

    function test_moduleSwaps_DoNotChangePhysicalCapacity() public {
        openTaker1Long();
        (uint128 longCloseBefore, uint128 shortCloseBefore) = perp.physicalCloseCapacity();

        vm.startPrank(address(marketGovernor));
        perp.setBeacon(new FixedBeacon(INITIAL_INDEX * 12 / 10));
        perp.setPricingModule(new Pricing(CORE_OWNER, 0.1e18));
        perp.setFundingModule(new Funding(CORE_OWNER, WAD, WAD));
        perp.setFeesModule(
            new Fees(
                CORE_OWNER,
                0.0001e6,
                0.001e6,
                Fees.LpFeeConfig(0.01e6, 0.01e6, 1, 0, 1e6),
                0.8e18,
                0.0125e18,
                0.45e18,
                0.01e6
            )
        );
        perp.setMarginRatiosModule(
            new MarginRatios(
                CORE_OWNER,
                uint48(TIMELOCK_DELAY),
                MarginRatios.Ratios(1e6, 0.9e6, 0.8e6),
                MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
            )
        );
        perp.setPriceImpactModule(new PriceImpact(CORE_OWNER, 0.1e18));
        vm.stopPrank();
        skip(1 hours);
        perp.touch();

        (uint128 longCloseAfter, uint128 shortCloseAfter) = perp.physicalCloseCapacity();
        assertEq(longCloseAfter, longCloseBefore);
        assertEq(shortCloseAfter, shortCloseBefore);
    }
}

/// @dev Unbounded price-impact module: isolates the close-capacity guarantee from the band, so a close
/// that fails could only fail on pool liquidity itself.
contract WidePriceImpact is IPriceImpact {
    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (0, type(uint256).max);
    }
}
