// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Vm} from "forge-std/Vm.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Events.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";

contract AdjustTakerTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public maker1PosId;
    uint256 public taker1PosId;
    uint256 public taker2PosId;
    Position public taker1PosBefore;
    Position public taker2PosBefore;

    OpenInterest public oiBefore;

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

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();
        taker1PosBefore = position(perp, taker1PosId);

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        taker2PosId = perp.openTaker(taker2Params);
        vm.stopPrank();
        taker2PosBefore = position(perp, taker2PosId);

        oiBefore = perp.openInterest();
    }

    function test_adjustTaker_AddMargin() public {
        int128 marginDelta = 5e6; // add $5 of margin

        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
        deal(USDC, TAKER_2_HOLDER, uint128(marginDelta));
        uint256 taker1HolderBalanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint256 taker2HolderBalanceBefore = USDC.balanceOf(TAKER_2_HOLDER);

        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: marginDelta,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(adjustTaker1Params);
        vm.stopPrank();

        AdjustTakerParams memory adjustTaker2Params = AdjustTakerParams({
            posId: taker2PosId,
            marginDelta: marginDelta,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.startPrank(TAKER_2_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(adjustTaker2Params);
        vm.stopPrank();

        Position memory taker1After = position(perp, taker1PosId);
        Position memory taker2After = position(perp, taker2PosId);
        assertEq(taker1After.margin, taker1PosBefore.margin + uint128(marginDelta));
        assertEq(taker2After.margin, taker2PosBefore.margin + uint128(marginDelta));
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), taker1HolderBalanceBefore - uint128(marginDelta));
        assertEq(USDC.balanceOf(TAKER_2_HOLDER), taker2HolderBalanceBefore - uint128(marginDelta));
    }

    function test_adjustTaker_RemoveMargin() public {
        uint256 taker1HolderBalanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint256 taker2HolderBalanceBefore = USDC.balanceOf(TAKER_2_HOLDER);

        int128 marginDelta = -1e6; // remove $1 of margin

        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: marginDelta,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);

        AdjustTakerParams memory adjustTaker2Params = AdjustTakerParams({
            posId: taker2PosId,
            marginDelta: marginDelta,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(adjustTaker2Params);

        Position memory taker1After = position(perp, taker1PosId);
        Position memory taker2After = position(perp, taker2PosId);
        assertEq(taker1After.margin, taker1PosBefore.margin - uint128(marginDelta.abs()));
        assertEq(taker2After.margin, taker2PosBefore.margin - uint128(marginDelta.abs()));
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), taker1HolderBalanceBefore + uint128(marginDelta.abs()));
        assertEq(USDC.balanceOf(TAKER_2_HOLDER), taker2HolderBalanceBefore + uint128(marginDelta.abs()));
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenRemovingMarginBelowInitial() public {
        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        perp.openMaker(maker2Params);
        vm.stopPrank();

        taker1Params.margin = 15e6;
        taker1Params.perpDelta = 1.2e6;
        deal(USDC, TAKER_1_OPENER, taker1Params.margin);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), taker1Params.margin);
        uint256 posId = perp.openTaker(taker1Params);
        vm.stopPrank();

        AdjustTakerParams memory adjustTakerParams = AdjustTakerParams({
            posId: posId,
            marginDelta: -9e6,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTakerParams);
    }

    function test_adjustTaker_BuyPerps() public {
        (,, uint256 ammPriceBefore,) = perp.poolState();

        int128 perpDelta = 0.01e6; // buy 0.01 perps

        // increases the size of the long
        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: perpDelta,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);

        (,, uint256 ammPriceAfterFirstBuy,) = perp.poolState();
        assertGt(ammPriceAfterFirstBuy, ammPriceBefore);

        // decreases the size of the short
        AdjustTakerParams memory adjustTaker2Params = AdjustTakerParams({
            posId: taker2PosId,
            marginDelta: 0,
            perpDelta: perpDelta,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(adjustTaker2Params);

        (,, uint256 ammPriceAfterSecondBuy,) = perp.poolState();
        assertGt(ammPriceAfterSecondBuy, ammPriceAfterFirstBuy);

        Position memory taker1After = position(perp, taker1PosId);
        Position memory taker2After = position(perp, taker2PosId);
        assertEq(taker1After.delta.amount0(), taker1PosBefore.delta.amount0() + perpDelta);
        assertEq(taker2After.delta.amount0(), taker2PosBefore.delta.amount0() + perpDelta);
        assertLt(taker1After.delta.amount1(), taker1PosBefore.delta.amount1());
        assertLt(taker2After.delta.amount1(), taker2PosBefore.delta.amount1());

        OpenInterest memory oiAfter = perp.openInterest();
        assertEq(oiAfter.long, oiBefore.long + perpDelta.abs());
        assertEq(oiAfter.short, oiBefore.short - perpDelta.abs());
    }

    function test_adjustTaker_SellPerps() public {
        (,, uint256 ammPriceBefore,) = perp.poolState();

        int128 perpDelta = -0.01e6; // sell 0.01 perps

        // decreases the size of the long
        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: perpDelta,
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);

        (,, uint256 ammPriceAfterFirstSell,) = perp.poolState();
        assertLt(ammPriceAfterFirstSell, ammPriceBefore);

        // increases the size of the short
        AdjustTakerParams memory adjustTaker2Params = AdjustTakerParams({
            posId: taker2PosId,
            marginDelta: 0,
            perpDelta: perpDelta,
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(adjustTaker2Params);

        (,, uint256 ammPriceAfterSecondSell,) = perp.poolState();
        assertLt(ammPriceAfterSecondSell, ammPriceAfterFirstSell);

        Position memory taker1After = position(perp, taker1PosId);
        Position memory taker2After = position(perp, taker2PosId);
        assertEq(taker1After.delta.amount0(), taker1PosBefore.delta.amount0() + perpDelta);
        assertEq(taker2After.delta.amount0(), taker2PosBefore.delta.amount0() + perpDelta);
        assertGt(taker1After.delta.amount1(), taker1PosBefore.delta.amount1());
        assertGt(taker2After.delta.amount1(), taker2PosBefore.delta.amount1());

        OpenInterest memory oiAfter = perp.openInterest();
        assertEq(oiAfter.long, oiBefore.long - perpDelta.abs());
        assertEq(oiAfter.short, oiBefore.short + perpDelta.abs());
    }

    function test_adjustTaker_Close() public {
        AdjustTakerParams memory adjustTakerParams = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: -taker1PosBefore.delta.amount0(),
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(-taker1PosBefore.delta.amount0()),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTakerParams);

        AdjustTakerParams memory adjustTaker2Params = AdjustTakerParams({
            posId: taker2PosId,
            marginDelta: 0,
            perpDelta: -taker2PosBefore.delta.amount0(),
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(-taker2PosBefore.delta.amount0()),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(adjustTaker2Params);

        assertEq(perp.positionOwner(taker1PosId), address(0), "full close clears ownership");
        assertEq(perp.positionOwner(taker2PosId), address(0), "full close clears ownership");

        Position memory taker1After = position(perp, taker1PosId);
        Position memory taker2After = position(perp, taker2PosId);
        assertEq(taker1After.delta.amount0(), 0);
        assertEq(taker2After.delta.amount0(), 0);
        assertEq(taker1After.delta.amount1(), 0);
        assertEq(taker2After.delta.amount1(), 0);

        Taker memory taker1AfterDetails = takerDetails(perp, taker1PosId);
        Taker memory taker2AfterDetails = takerDetails(perp, taker2PosId);
        assertEq(taker1AfterDetails.lastLongUtilPaymentsX96, 0);
        assertEq(taker1AfterDetails.lastShortUtilPaymentsX96, 0);
        assertEq(taker2AfterDetails.lastLongUtilPaymentsX96, 0);
        assertEq(taker2AfterDetails.lastShortUtilPaymentsX96, 0);

        OpenInterest memory oiAfter = perp.openInterest();
        assertEq(oiAfter.long, 0);
        assertEq(oiAfter.short, 0);
    }

    function test_adjustTaker_Reverts_DeadlineExpired() public {
        AdjustTakerParams memory params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: 0
        });
        vm.expectRevert(DeadlineExpired.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(params);
        assertEq(perp.positionOwner(taker1PosId), TAKER_1_HOLDER);
    }

    function test_adjustTaker_DeadlineEqualsBlockTimestamp() public {
        AdjustTakerParams memory params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: uint64(block.timestamp)
        });
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(params);
        assertEq(perp.positionOwner(taker1PosId), TAKER_1_HOLDER);
    }

    function test_adjustTaker_Reverts_UnauthorizedCaller() public {
        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(UnauthorizedCaller.selector);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_NonTakerPosition() public {
        AdjustTakerParams memory adjustTakerParams = AdjustTakerParams({
            posId: maker1PosId,
            marginDelta: 0,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(NonTakerPosition.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustTaker(adjustTakerParams);
    }

    function test_adjustTaker_Reverts_MaxAmtExceeded() public {
        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: 1,
            amt1Limit: 0,
            maxTotalFee: boundUSwapFee(1),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_MinAmtUnmet() public {
        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: -1,
            amt1Limit: type(uint256).max,
            maxTotalFee: boundUSwapFee(-1),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(MinAmtUnmet.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_LongUtilizationExceeded() public {
        uint128 longCap = perp.capacity().long;
        uint256 remainingLongCap = longCap - oiBefore.long;

        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: remainingLongCap.toInt256() + 1,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(remainingLongCap.toInt256() + 1),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(LongUtilizationExceeded.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_ShortUtilizationExceeded() public {
        uint128 shortCap = perp.capacity().short;
        uint256 remainingShortCap = shortCap - oiBefore.short;

        AdjustTakerParams memory adjustTaker2Params = AdjustTakerParams({
            posId: taker2PosId,
            marginDelta: 0,
            perpDelta: -remainingShortCap.toInt256() - 1,
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(-remainingShortCap.toInt256() - 1),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(ShortUtilizationExceeded.selector);
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(adjustTaker2Params);
    }

    /// @dev Gas-griefing regression (mirrors the openTaker test): capacity-exceeding adjusts are
    /// rejected before the swap runs. The bound sits halfway between measured post/pre-fix costs.
    function test_adjustTaker_UtilizationRevertSkipsSwapGas() public {
        // a successful adjust first, so the revert below runs against realistic warm state
        vm.startPrank(TAKER_2_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker2PosId,
                marginDelta: 0,
                perpDelta: -0.1e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-0.1e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        // capacity-exceeding adjust on the same position
        uint256 remainingShortCap = perp.capacity().short - perp.openInterest().short;
        AdjustTakerParams memory params = AdjustTakerParams({
            posId: taker2PosId,
            marginDelta: 0,
            perpDelta: -remainingShortCap.toInt256() - 1,
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(-remainingShortCap.toInt256() - 1),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        uint256 gasBefore = gasleft();
        try perp.adjustTaker(params) {
            revert("should have reverted");
        } catch {}
        uint256 revertGas = gasBefore - gasleft();
        vm.stopPrank();

        // measured: ~8k post-fix (warm-slot pre-accrue exit) vs ~73k pre-fix (full swap path);
        // 35k sits between with ~2x headroom on both sides
        assertLt(revertGas, 35_000, "utilization revert skips the swap path");
    }

    function test_adjustTaker_Reverts_MarginTooLow() public {
        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: MIN_OPENING_MARGIN.toInt128() - taker1PosBefore.margin.toInt128() - 1,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(MarginTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    /// @dev With consistent capacity accounting, the pre-swap utilization check binds at least as
    /// tightly as pool liquidity (fillable - headroom == oi.short for pure taker flows), so
    /// reaching InsufficientLiquidityToFill requires stored capacity to overstate fillable
    /// liquidity. The wedge: a maker removing liquidity while price sits below their open price
    /// removes more fillable amount0 than prorated capacity, leaving cap.long > fillable.
    function test_adjustTaker_Reverts_InsufficientLiquidityToFill() public {
        // big maker2 so its later removal dominates the accounting gap
        OpenMakerParams memory bigMaker2 = maker2Params;
        bigMaker2.liquidity = 300000000;
        bigMaker2.margin = 500e6;
        deal(USDC, MAKER_2_OPENER, bigMaker2.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), bigMaker2.margin);
        uint256 maker2PosId_ = perp.openMaker(bigMaker2);
        vm.stopPrank();

        // taker2 deepens the short, displacing price below maker2's open price
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker2PosId,
                marginDelta: 0,
                perpDelta: -0.8e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-0.8e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        // maker2 removes 90% below its open price: capacity drops by the prorated open-price
        // amount, fillable drops by the larger current-price amount
        vm.prank(MAKER_2_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker2PosId_,
                marginDelta: 0,
                liquidityDelta: -int128(uint128(bigMaker2.liquidity)) * 9 / 10,
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        // taker2 fully closes (in steps, letting the EMA follow so price impact stays in bounds)
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker2PosId,
                marginDelta: 0,
                perpDelta: 0.6e6,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(0.6e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        skip(1 hours);
        perp.touch();
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker2PosId,
                marginDelta: 0,
                perpDelta: 0.6e6,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(0.6e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        skip(1 hours);
        perp.touch();

        // within capacity headroom (pre-swap check passes) but beyond fillable liquidity
        uint128 headroom = perp.capacity().long - perp.openInterest().long;
        int256 perpDelta = int256(uint256(headroom));
        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: perpDelta,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(InsufficientLiquidityToFill.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_PriceImpactTooHigh() public {
        // a large wide-range maker keeps capacity headroom far above the price-impact threshold,
        // so the delta below passes the pre-swap utilization check yet breaks the 10% bound
        OpenMakerParams memory bigMaker2 = maker2Params;
        bigMaker2.liquidity = 300000000;
        bigMaker2.margin = 500e6;
        deal(USDC, MAKER_2_OPENER, bigMaker2.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), bigMaker2.margin);
        perp.openMaker(bigMaker2);
        vm.stopPrank();

        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: 3e6,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(3e6),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        // Allow EMAs to update
        skip(1 hours);
        perp.touch();

        skip(22 hours); // taker pays funding over time

        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: 0.01e6,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(0.01e6),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_NegativeMargin() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        // Allow EMAs to update
        skip(1 hours);
        perp.touch();

        skip(2 weeks); // taker pays funding over time

        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: 0.01e6,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(0.01e6),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(NegativeMargin.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_CannotCreateBadDebt() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        // Allow EMAs to update
        skip(1 hours);
        perp.touch();

        skip(2 weeks); // taker pays funding over time

        AdjustTakerParams memory adjustTaker1Params = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: 0,
            perpDelta: -taker1PosBefore.delta.amount0(),
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(-taker1PosBefore.delta.amount0()),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(adjustTaker1Params);
    }

    /// @dev Added margin is credited before the swap so creator/protocol socialization uses
    /// `totalMargin + marginDelta + badDebt` as the claim base.
    function test_adjustTaker_WithBadDebt_SocializesAgainstAddedMargin() public {
        (Perp highFeePerp, uint256 shortPosId, uint24 totalSwapFee) = _highFeeMarketWithBadDebtAndShort();

        SolvencyState memory solvencyBefore = highFeePerp.solvencyState();
        FeeFund memory feeFundBefore = highFeePerp.feeFund();
        assertGt(solvencyBefore.badDebt, 0);

        int128 marginDelta = 100e6;
        int256 perpDelta = TAKER_2_PERP_DELTA;
        deal(USDC, TAKER_2_HOLDER, uint128(marginDelta));
        uint256 holderUsdcBefore = USDC.balanceOf(TAKER_2_HOLDER);

        vm.startPrank(TAKER_2_HOLDER);
        USDC.safeApprove(address(highFeePerp), uint128(marginDelta));
        vm.recordLogs();
        highFeePerp.adjustTaker(
            AdjustTakerParams({
                posId: shortPosId,
                marginDelta: marginDelta,
                perpDelta: perpDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFeeAtIndex(perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee),
                reduceOnly: false,
                deadline: uint64(block.timestamp + EXPIRE_AFTER)
            })
        );
        vm.stopPrank();

        SwapResult memory sr = _swapResultFromTakerAdjusted(vm.getRecordedLogs());

        uint256 nonInsurance = sr.protocolFeeAmt + sr.creatorFeeAmt;
        assertGt(nonInsurance, 0);

        uint256 oldClaimBase = uint256(solvencyBefore.totalMargin) + uint256(solvencyBefore.badDebt);
        uint256 claimBase = oldClaimBase + uint256(uint128(marginDelta));
        uint256 oldHaircut = nonInsurance.fullMulDivUp(solvencyBefore.badDebt, oldClaimBase);
        uint256 haircut = nonInsurance.fullMulDivUp(solvencyBefore.badDebt, claimBase);
        if (oldHaircut > solvencyBefore.badDebt) oldHaircut = solvencyBefore.badDebt;
        if (haircut > solvencyBefore.badDebt) haircut = solvencyBefore.badDebt;
        assertNotEq(oldHaircut, haircut);

        uint256 remaining = nonInsurance - haircut;
        uint256 protocolCredit = remaining.fullMulDiv(sr.protocolFeeAmt, nonInsurance);
        uint256 creatorCredit = remaining - protocolCredit;

        uint256 debtAfterHaircut = uint256(solvencyBefore.badDebt) - haircut;
        uint256 insuranceRepay = sr.insuranceFeeAmt > debtAfterHaircut ? debtAfterHaircut : sr.insuranceFeeAmt;
        uint256 remainingInsurance = sr.insuranceFeeAmt - insuranceRepay;

        SolvencyState memory solvencyAfter = highFeePerp.solvencyState();
        FeeFund memory feeFundAfter = highFeePerp.feeFund();

        assertEq(feeFundAfter.protocolFees - feeFundBefore.protocolFees, protocolCredit);
        assertEq(feeFundAfter.creatorFees - feeFundBefore.creatorFees, creatorCredit);
        assertEq(solvencyBefore.badDebt - solvencyAfter.badDebt, haircut + insuranceRepay);
        assertEq(
            uint256(solvencyBefore.totalMargin) + uint256(uint128(marginDelta)) - solvencyAfter.totalMargin,
            sr.feeFundFeeAmt
        );
        assertEq(sr.feeFundFeeAmt, remaining + remainingInsurance);
        assertEq(holderUsdcBefore - USDC.balanceOf(TAKER_2_HOLDER), uint256(uint128(marginDelta)));
    }

    /// @dev Withdrawals stay after fee socialization so they do not shrink this transaction's claim base.
    function test_adjustTaker_WithBadDebt_WithdrawalDoesNotShrinkClaimBase() public {
        (Perp highFeePerp, uint256 shortPosId, uint24 totalSwapFee) = _highFeeMarketWithBadDebtAndShort();

        SolvencyState memory solvencyBefore = highFeePerp.solvencyState();
        FeeFund memory feeFundBefore = highFeePerp.feeFund();
        assertGt(solvencyBefore.badDebt, 0);

        int128 marginDelta = -1e6;
        int256 perpDelta = TAKER_2_PERP_DELTA;

        vm.prank(TAKER_2_HOLDER);
        vm.recordLogs();
        highFeePerp.adjustTaker(
            AdjustTakerParams({
                posId: shortPosId,
                marginDelta: marginDelta,
                perpDelta: perpDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFeeAtIndex(perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee),
                reduceOnly: false,
                deadline: uint64(block.timestamp + EXPIRE_AFTER)
            })
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();
        SwapResult memory sr = _swapResultFromTakerAdjusted(logs);
        uint256 nonInsurance = sr.protocolFeeAmt + sr.creatorFeeAmt;
        assertGt(nonInsurance, 0);

        uint256 claimBase = uint256(solvencyBefore.totalMargin) + uint256(solvencyBefore.badDebt);
        uint256 shrunkBase = claimBase - uint256(uint128(-marginDelta));
        uint256 haircut = nonInsurance.fullMulDivUp(solvencyBefore.badDebt, claimBase);
        uint256 shrunkHaircut = nonInsurance.fullMulDivUp(solvencyBefore.badDebt, shrunkBase);
        if (haircut > solvencyBefore.badDebt) haircut = solvencyBefore.badDebt;
        if (shrunkHaircut > solvencyBefore.badDebt) shrunkHaircut = solvencyBefore.badDebt;
        assertNotEq(haircut, shrunkHaircut);

        uint256 remaining = nonInsurance - haircut;
        uint256 protocolCredit = remaining.fullMulDiv(sr.protocolFeeAmt, nonInsurance);
        uint256 creatorCredit = remaining - protocolCredit;

        uint256 swapHaircut = _swapLossHaircut(logs, nonInsurance);
        assertEq(swapHaircut, haircut);
        assertNotEq(swapHaircut, shrunkHaircut);

        FeeFund memory feeFundAfter = highFeePerp.feeFund();
        assertEq(feeFundAfter.protocolFees - feeFundBefore.protocolFees, protocolCredit);
        assertEq(feeFundAfter.creatorFees - feeFundBefore.creatorFees, creatorCredit);
    }

    /// @dev A full close may deposit margin and trade in the same call. The deposit must enter the swap-fee
    /// claim base, while the resulting close payout must still bear the remaining bad-debt haircut.
    function test_adjustTaker_WithBadDebt_DepositAndFullCloseSocializesBothFeesAndPayout() public {
        (Perp highFeePerp, uint256 shortPosId, uint24 totalSwapFee) = _highFeeMarketWithBadDebtAndShort();

        SolvencyState memory solvencyBefore = highFeePerp.solvencyState();
        assertGt(solvencyBefore.badDebt, 0);

        Position memory shortBefore = position(highFeePerp, shortPosId);
        int128 marginDelta = 5e6;
        deal(USDC, TAKER_2_HOLDER, uint128(marginDelta));
        uint256 holderUsdcBefore = USDC.balanceOf(TAKER_2_HOLDER);
        uint256 perpUsdcBefore = USDC.balanceOf(address(highFeePerp));

        vm.startPrank(TAKER_2_HOLDER);
        USDC.safeApprove(address(highFeePerp), uint128(marginDelta));
        vm.recordLogs();
        highFeePerp.adjustTaker(
            AdjustTakerParams({
                posId: shortPosId,
                marginDelta: marginDelta,
                perpDelta: -int256(shortBefore.delta.amount0()),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFeeAtIndex(
                    -int256(shortBefore.delta.amount0()), MAX_DEFAULT_SWAP_INDEX, totalSwapFee
                ),
                reduceOnly: false,
                deadline: uint64(block.timestamp + EXPIRE_AFTER)
            })
        );
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        SwapResult memory sr = _swapResultFromTakerClosed(logs);
        uint256 nonInsurance = sr.protocolFeeAmt + sr.creatorFeeAmt;
        assertGt(nonInsurance, 0);

        uint256 claimBase =
            uint256(solvencyBefore.totalMargin) + uint256(solvencyBefore.badDebt) + uint256(uint128(marginDelta));
        uint256 expectedSwapHaircut = nonInsurance.fullMulDivUp(solvencyBefore.badDebt, claimBase);
        if (expectedSwapHaircut > solvencyBefore.badDebt) expectedSwapHaircut = solvencyBefore.badDebt;
        assertEq(_swapLossHaircut(logs, nonInsurance), expectedSwapHaircut);

        (uint256 grossPayout, uint256 payoutHaircut, uint128 badDebtAfter) = _lastLossSocialized(logs);
        assertGt(payoutHaircut, 0, "full-close payout must share remaining bad debt");
        uint256 actualPayout = grossPayout - payoutHaircut;

        assertEq(
            USDC.balanceOf(TAKER_2_HOLDER),
            holderUsdcBefore - uint256(uint128(marginDelta)) + actualPayout,
            "holder receives only the socialized close payout"
        );
        assertEq(
            USDC.balanceOf(address(highFeePerp)),
            perpUsdcBefore + uint256(uint128(marginDelta)) - actualPayout,
            "perp USDC follows deposit less actual payout"
        );
        assertEq(highFeePerp.solvencyState().badDebt, badDebtAfter);
        assertGe(USDC.balanceOf(address(highFeePerp)), highFeePerp.accountedTvl());
        assertEq(highFeePerp.positionOwner(shortPosId), address(0));
    }

    /// @dev Deposit is pulled before swap/limit checks, so those reverts must restore USDC and solvency.
    function test_adjustTaker_FailedAdjust_LeavesBalancesAndSolvencyUnchanged() public {
        OpenMakerParams memory bigMaker2 = maker2Params;
        bigMaker2.liquidity = 300000000;
        bigMaker2.margin = 500e6;
        deal(USDC, MAKER_2_OPENER, bigMaker2.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), bigMaker2.margin);
        perp.openMaker(bigMaker2);
        vm.stopPrank();

        int128 marginDelta = 5e6;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
        vm.prank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));

        uint256 holderUsdcBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint256 perpUsdcBefore = USDC.balanceOf(address(perp));
        SolvencyState memory solvencyBefore = perp.solvencyState();
        FeeFund memory feeFundBefore = perp.feeFund();

        AdjustTakerParams memory swapFail = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: marginDelta,
            perpDelta: 3e6,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(3e6),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(swapFail);
        _assertAdjustTakerStateUnchanged(holderUsdcBefore, perpUsdcBefore, solvencyBefore, feeFundBefore);

        AdjustTakerParams memory limitFail = AdjustTakerParams({
            posId: taker1PosId,
            marginDelta: marginDelta,
            perpDelta: 0.01e6,
            amt1Limit: 0,
            maxTotalFee: boundUSwapFee(0.01e6),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(limitFail);
        _assertAdjustTakerStateUnchanged(holderUsdcBefore, perpUsdcBefore, solvencyBefore, feeFundBefore);
    }

    /// @dev Positive margin is transferred before the swap, but a later health-gate revert must roll back the
    /// transfer together with the AMM, position, OI, fee-fund, and solvency writes.
    function test_adjustTaker_PositiveDepositThenHealthRevert_RollsBackAllState() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(22 hours);

        int128 marginDelta = 1;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
        vm.prank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));

        uint256 holderUsdcBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint256 perpUsdcBefore = USDC.balanceOf(address(perp));
        SolvencyState memory solvencyBefore = perp.solvencyState();
        FeeFund memory feeFundBefore = perp.feeFund();
        Position memory posBefore = position(perp, taker1PosId);
        Taker memory takerBefore = takerDetails(perp, taker1PosId);
        OpenInterest memory openInterestBefore = perp.openInterest();
        (int24 tickBefore, uint160 sqrtPriceBefore, uint256 ammPriceBefore, uint128 liquidityBefore) = perp.poolState();

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker1PosId,
                marginDelta: marginDelta,
                perpDelta: 0.01e6,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(0.01e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        _assertAdjustTakerStateUnchanged(holderUsdcBefore, perpUsdcBefore, solvencyBefore, feeFundBefore);

        Position memory posAfter = position(perp, taker1PosId);
        assertEq(posAfter.delta.amount0(), posBefore.delta.amount0());
        assertEq(posAfter.delta.amount1(), posBefore.delta.amount1());
        assertEq(posAfter.margin, posBefore.margin);
        assertEq(posAfter.lastCumlFundingX96, posBefore.lastCumlFundingX96);

        Taker memory takerAfter = takerDetails(perp, taker1PosId);
        assertEq(takerAfter.lastLongUtilPaymentsX96, takerBefore.lastLongUtilPaymentsX96);
        assertEq(takerAfter.lastShortUtilPaymentsX96, takerBefore.lastShortUtilPaymentsX96);

        OpenInterest memory openInterestAfter = perp.openInterest();
        assertEq(openInterestAfter.long, openInterestBefore.long);
        assertEq(openInterestAfter.short, openInterestBefore.short);

        (int24 tickAfter, uint160 sqrtPriceAfter, uint256 ammPriceAfter, uint128 liquidityAfter) = perp.poolState();
        assertEq(tickAfter, tickBefore);
        assertEq(sqrtPriceAfter, sqrtPriceBefore);
        assertEq(ammPriceAfter, ammPriceBefore);
        assertEq(liquidityAfter, liquidityBefore);
    }

    function test_adjustTaker_AddMarginAndBuyPerps() public {
        int128 marginDelta = 5e6;
        int128 perpDelta = 0.01e6;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
        uint256 holderUsdcBefore = USDC.balanceOf(TAKER_1_HOLDER);

        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker1PosId,
                marginDelta: marginDelta,
                perpDelta: perpDelta,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(perpDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        Position memory taker1After = position(perp, taker1PosId);
        assertEq(taker1After.delta.amount0(), taker1PosBefore.delta.amount0() + perpDelta);
        assertGt(taker1After.margin, taker1PosBefore.margin);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), holderUsdcBefore - uint128(marginDelta));
    }

    function _highFeeMarketWithBadDebtAndShort()
        internal
        returns (Perp highFeePerp, uint256 shortPosId, uint24 totalSwapFee)
    {
        totalSwapFee = 0.05e6 + 0.001e6 + 0.01e6 + PROTOCOL_FEE;
        Modules memory highFeeModules = modules;
        highFeeModules.fees = new FlatFees(0.05e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 0.01e6);
        taker1Params.maxTotalFee = boundUSwapFeeAtIndex(taker1Params.perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee);
        taker2Params.maxTotalFee = boundUSwapFeeAtIndex(taker2Params.perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee);
        highFeePerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                highFeeModules,
                EMA_WINDOW,
                LATENCY,
                bytes32("adjust-margin-base"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(highFeePerp), MAKER_1_MARGIN);
        highFeePerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(highFeePerp), MAKER_2_MARGIN);
        highFeePerp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(highFeePerp), TAKER_1_MARGIN);
        uint256 longPosId = highFeePerp.openTaker(taker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(highFeePerp), TAKER_2_MARGIN);
        shortPosId = highFeePerp.openTaker(taker2Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 1 / 2);
        highFeePerp.touch();
        skip(1 hours);
        highFeePerp.touch();
        skip(1 days);
        highFeePerp.touch();

        uint128 longAmount = int256(position(highFeePerp, longPosId).delta.amount0()).abs().toUint128();
        vm.prank(LIQUIDATOR);
        highFeePerp.liquidateTaker(longPosId, LIQUIDATION_FEE_RECIPIENT, longAmount);
    }

    function _swapResultFromTakerAdjusted(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == TakerAdjusted.selector) {
                (,, sr,,) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256));
                return sr;
            }
        }
        revert("TakerAdjusted not found");
    }

    function _swapResultFromTakerClosed(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == TakerClosed.selector) {
                (,, sr,,) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256));
                return sr;
            }
        }
        revert("TakerClosed not found");
    }

    function _swapLossHaircut(Vm.Log[] memory logs, uint256 nonInsurance) internal pure returns (uint256 feeCharged) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != LossSocialized.selector) continue;
            (uint256 originalAmt, uint256 charged,) = abi.decode(logs[i].data, (uint256, uint256, uint128));
            if (originalAmt == nonInsurance) return charged;
        }
        revert("swap LossSocialized not found");
    }

    function _lastLossSocialized(Vm.Log[] memory logs)
        internal
        pure
        returns (uint256 originalAmount, uint256 feeCharged, uint128 badDebtAfter)
    {
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == LossSocialized.selector) {
                return abi.decode(logs[i - 1].data, (uint256, uint256, uint128));
            }
        }
        revert("LossSocialized not found");
    }

    function _assertAdjustTakerStateUnchanged(
        uint256 holderUsdcBefore,
        uint256 perpUsdcBefore,
        SolvencyState memory solvencyBefore,
        FeeFund memory feeFundBefore
    ) internal view {
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), holderUsdcBefore);
        assertEq(USDC.balanceOf(address(perp)), perpUsdcBefore);

        SolvencyState memory solvency = perp.solvencyState();
        assertEq(solvency.totalMargin, solvencyBefore.totalMargin);
        assertEq(solvency.badDebt, solvencyBefore.badDebt);

        FeeFund memory feeFund = perp.feeFund();
        assertEq(feeFund.insurance, feeFundBefore.insurance);
        assertEq(feeFund.creatorFees, feeFundBefore.creatorFees);
        assertEq(feeFund.protocolFees, feeFundBefore.protocolFees);
    }
}
