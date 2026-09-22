// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {console2} from "forge-std/console2.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";
import {Fees} from "../../../src/modules/Fees.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

contract OpenMakerTest is Base {
    using SafeTransferLib for address;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.prank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
    }

    function test_openMaker() public {
        Cumulatives memory cumlsBefore = cumulatives(perp);

        uint256 gasBefore = gasleft();

        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);

        uint256 gasAfter = gasleft();
        console2.log("openMaker gas used", gasBefore - gasAfter);

        // position details
        Position memory pos = position(perp, posId);
        assertEq(perp.positionOwner(posId), MAKER_1_HOLDER);
        assertEq(pos.margin, MAKER_1_MARGIN);
        assertLt(pos.delta.amount0(), 0);
        assertLt(pos.delta.amount1(), 0);
        assertGe(pos.lastCumlFundingX96, cumlsBefore.fundingX96);

        // maker details
        Maker memory details = makerDetails(perp, posId);
        assertEq(details.tickLower, MAKER_1_TICK_LOWER);
        assertEq(details.tickUpper, MAKER_1_TICK_UPPER);
        assertEq(details.liquidity, MAKER_1_LIQUIDITY);
        assertGe(details.lastLongUtilEarningsX96, cumlsBefore.longUtilEarningsX96);
        assertGe(details.lastShortUtilEarningsX96, cumlsBefore.shortUtilEarningsX96);
        assertGt(details.capacity.long, 0);
        assertGt(details.capacity.short, 0);

        // perp last touch timestamp
        assertEq(perp.rates().lastTouch, block.timestamp);

        // perp state
        Capacity memory cap = perp.capacity();
        assertEq(cap.long, details.capacity.long);
        assertEq(cap.short, details.capacity.short);
        assertEq(perp.solvencyState().totalMargin, MAKER_1_MARGIN);
    }

    function test_openMaker_MaxMarginAccepted() public {
        uint128 maxMargin = uint128(type(int128).max);
        maker1Params.margin = maxMargin;
        deal(USDC, MAKER_1_OPENER, maxMargin);

        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), maxMargin);
        uint256 posId = perp.openMaker(maker1Params);
        vm.stopPrank();

        assertEq(perp.positions(posId).margin, maxMargin);
    }

    function test_openMaker_Reverts_DeadlineExpired() public {
        maker1Params.deadline = 0;
        vm.expectRevert(DeadlineExpired.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
        assertEq(perp.nextPosId(), 1);
    }

    function test_openMaker_DeadlineEqualsBlockTimestamp() public {
        maker1Params.deadline = uint64(block.timestamp);
        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);
        assertEq(perp.positionOwner(posId), MAKER_1_HOLDER);
        assertEq(perp.nextPosId(), 2);
    }

    function test_openMaker_Reverts_MarginTooHigh() public {
        maker1Params.margin = uint128(type(int128).max) + 1;

        vm.expectRevert(MarginTooHigh.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_MarginTooLow() public {
        maker1Params.margin = MIN_OPENING_MARGIN - 1;

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_TicksOutOfBounds() public {
        maker1Params.tickLower = MIN_TICK - TICK_SPACING;

        vm.expectRevert(TicksOutOfBounds.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);

        maker1Params.tickLower = MAKER_1_TICK_LOWER;
        maker1Params.tickUpper = MAX_TICK + TICK_SPACING;

        vm.expectRevert(TicksOutOfBounds.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_ZeroLiquidity() public {
        maker1Params.liquidity = 0;

        vm.expectRevert(ZeroLiquidity.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_ZeroCapacity() public {
        // narrow range straddling the current tick (39122) with dust liquidity: both capacity sides floor to zero
        maker1Params.tickLower = 39090;
        maker1Params.tickUpper = 39150;
        maker1Params.liquidity = 1000;

        vm.expectRevert(ZeroCapacity.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_MinimalCapacity() public {
        // same narrow range with just enough liquidity for both capacity sides to round to 1
        maker1Params.tickLower = 39090;
        maker1Params.tickUpper = 39150;
        maker1Params.liquidity = 6000;

        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);

        Maker memory details = makerDetails(perp, posId);
        assertGt(details.capacity.long, 0);
        assertGt(details.capacity.short, 0);
    }

    function test_openMaker_SingleSidedCapacity() public {
        // range fully below the current tick: long capacity is legitimately zero, short capacity is not
        maker1Params.tickLower = MAKER_2_TICK_LOWER;
        maker1Params.tickUpper = MAKER_1_TICK_LOWER;
        maker1Params.liquidity = 100000000;

        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);

        Maker memory details = makerDetails(perp, posId);
        assertEq(details.capacity.long, 0);
        assertGt(details.capacity.short, 0);
    }

    function test_openMaker_Reverts_MaxAmtExceeded() public {
        maker1Params.maxAmt0In = 0;
        maker1Params.maxAmt1In = 0;

        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_MarginRatioTooLow() public {
        maker1Params.liquidity += 100000000;

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    uint256 internal capacityNonce;

    function test_openMaker_OutOfRangeCapacityEarnsInRangeUtilization() public {
        (uint256 near,) = openCapacityMaker(38700, 39540, 335e6, 50e6);
        uint128 nearCapacity = makerDetails(perp, near).capacity.long;

        (uint256 probe,) = openCapacityMaker(45000, 45600, 100e6, 50e6);
        uint128 farLiquidity = uint128(uint256(100e6) * nearCapacity / makerDetails(perp, probe).capacity.long);
        (uint256 far,) = openCapacityMaker(45000, 45600, farLiquidity, 50e6);
        vm.prank(perp.positionOwner(probe));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: probe, marginDelta: 0, liquidityDelta: -100e6, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );
        assertApproxEqAbs(makerDetails(perp, far).capacity.long, nearCapacity, 1);

        openCapacityTaker(50e6, int256(uint256(nearCapacity) / 3));
        uint256 timestamp = block.timestamp;
        for (uint256 i; i < 12; ++i) {
            timestamp += 1 hours;
            vm.warp(timestamp);
            perp.touch();
        }

        PositionPreview memory nearPreview = perp.previewPosition(near);
        PositionPreview memory farPreview = perp.previewPosition(far);
        assertGt(nearPreview.pendingUtil, 0);
        assertApproxEqAbs(farPreview.pendingUtil, nearPreview.pendingUtil, 1, "equal utilization share");
        assertEq(farPreview.pendingLpFees, 0, "far range never trades");
        assertApproxEqAbs(farPreview.pendingFunding, 0, 1, "far range has no funding exposure");
        assertApproxEqAbs(farPreview.unrealizedPnl, 0, 100, "far range has no market exposure");
        assertLt(nearPreview.unrealizedPnl, 0, "in-range maker takes the adverse fill");
    }

    function test_openMaker_FarBelowRangeCheaplyZeroesShortUtilizationFee() public {
        Modules memory m = modules;
        m.fees = new Fees(
            address(this),
            100,
            1000,
            Fees.LpFeeConfig({
                startFee: 10000,
                targetFee: 100,
                liquidityDecay: 15000000,
                volatilityScaler: 200000,
                maxFeeMultiplier: 2000000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            10000
        );
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                m,
                EMA_WINDOW,
                LATENCY,
                "cheapShortCapacity",
                openWithdrawalConfig()
            )
        );
        (uint256 near,) = openCapacityMaker(38700, 39540, 335e6, 50e6);
        uint256 taker = openCapacityTaker(50e6, -int256(uint256(makerDetails(perp, near).capacity.short) * 70 / 100));
        uint256 baselineFee = perp.rates().shortUtilFeePerDay;
        assertGt(baselineFee, 0);

        uint256 snapshot = vm.snapshotState();
        uint256 dayLater = block.timestamp + 1 days;
        vm.warp(dayLater);
        perp.touch();
        uint256 baselinePaid = perp.previewPosition(taker).pendingUtil;
        assertGt(baselinePaid, 0);
        vm.revertToState(snapshot);

        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(MIN_TICK);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(MIN_TICK + TICK_SPACING);
        (uint256 attacker, uint256 attackerMargin) = openCapacityMaker(
            MIN_TICK,
            MIN_TICK + TICK_SPACING,
            LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtUpper, 5e6),
            uint128(MIN_OPENING_MARGIN)
        );
        assertEq(attackerMargin, MIN_OPENING_MARGIN);
        assertGt(makerDetails(perp, attacker).capacity.short, 1e12, "millions of perps of short capacity");
        assertEq(perp.rates().shortUtilFeePerDay, 0);

        vm.warp(dayLater);
        perp.touch();
        assertEq(perp.previewPosition(taker).pendingUtil, 0, "short taker pays no utilization fee");
        assertEq(perp.previewPosition(near).pendingUtil, 0, "in-range maker earns nothing");
    }

    function openCapacityMaker(int24 tickLower, int24 tickUpper, uint128 liquidity, uint128 margin)
        internal
        returns (uint256 posId, uint256 postedMargin)
    {
        address holder = address(uint160(0xA0A0000 + ++capacityNonce));
        for (uint256 i; i < 40; ++i) {
            deal(USDC, holder, margin);
            vm.startPrank(holder);
            USDC.safeApprove(address(perp), margin);
            try perp.openMaker(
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
            ) returns (
                uint256 openedId
            ) {
                vm.stopPrank();
                return (openedId, margin);
            } catch {
                vm.stopPrank();
                margin = margin * 11 / 10;
            }
        }
        revert("could not open maker");
    }

    function openCapacityTaker(uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        address holder = address(uint160(0xB0B0000 + ++capacityNonce));
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: holder,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? type(uint256).max : 0,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }
}
