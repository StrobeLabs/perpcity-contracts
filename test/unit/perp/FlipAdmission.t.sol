// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {Errors} from "src/libraries/Errors.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FlatFees, FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev Side flips settle close-then-open on the same posId; same-side increases keep one swap and
/// split admission legs so a new fill cannot cancel a prior loss for initial-margin admission.
contract FlipAdmissionTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    uint256 internal constant SIZE = 10e6;
    uint128 internal constant SHORT_MARGIN = 60e6;
    int24 internal constant TICK_LOWER = 30_000;
    int24 internal constant TICK_UPPER = 48_000;
    uint128 internal constant LIQUIDITY = 1e12;
    uint128 internal constant ARB_MARGIN = 200_000e6;

    Perp internal perp;

    function setUp() public override {
        super.setUp();
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        modules.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        modules.marginRatios = new FlatMarginRatios(0, 0, 0, 0.1e6, 0.07e6, 0.04e6);
        modules.priceImpact = new PriceImpact(CORE_OWNER, 0.02e18);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        _seedMaker(perp);
    }

    function test_adjustTaker_FlipThenWithdraw_MeetsAdmissionAndKeepsSingleLeg() public {
        uint256 shortId = _openTaker(-int256(SIZE), SHORT_MARGIN);
        updateBeacon(INITIAL_INDEX * 108 / 100);
        _liftPool(INITIAL_INDEX * 104 / 100);

        int256 flipDelta = _minMarginDelta(shortId, 2 * int256(SIZE));
        _applyAdjust(shortId, int128(flipDelta), 2 * int256(SIZE));

        Position memory afterFlip = position(perp, shortId);
        assertEq(afterFlip.leg1.amount0, 0, "flip replaces with one leg");
        assertEq(afterFlip.leg0.amount0, afterFlip.delta.amount0(), "single leg equals delta");
        assertEq(afterFlip.leg0.amount1, afterFlip.delta.amount1(), "gap 0 after flip");

        int256 withdraw = _minMarginDelta(shortId, 0);
        if (withdraw < 0) _applyAdjust(shortId, int128(withdraw), 0);
        assertTrue(perp.previewPosition(shortId).meetsInitialMargin, "post-withdraw below admission");
    }

    function test_adjustTaker_FlipThenWithdraw_BadDebtMatchesSuppressedPayoutCloseOpen() public {
        modules.priceImpact = new PriceImpact(CORE_OWNER, 0.5e18);
        Perp wide = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("flip-bad-debt"),
                openWithdrawalConfig()
            )
        );
        _seedMaker(wide);

        uint256 posId = _openTakerOn(wide, -int256(SIZE), 300e6);
        updateBeacon(INITIAL_INDEX * 140 / 100);
        _liftPoolOn(wide, INITIAL_INDEX * 120 / 100);

        uint256 snap = vm.snapshotState();
        (uint256 splitId,) = _closeThenReopenKeepEquityOn(wide, posId, int256(SIZE));
        int256 wSplit = _minMarginDeltaOn(wide, splitId, 0);
        if (wSplit < 0) _applyAdjustOn(wide, splitId, int128(wSplit), 0);
        _crashAndLiquidate(wide, splitId);
        uint128 splitBadDebt = wide.solvencyState().badDebt;
        vm.revertToState(snap);

        int256 flipDelta = _minMarginDeltaOn(wide, posId, 2 * int256(SIZE));
        _applyAdjustOn(wide, posId, int128(flipDelta), 2 * int256(SIZE));
        int256 withdraw = _minMarginDeltaOn(wide, posId, 0);
        if (withdraw < 0) _applyAdjustOn(wide, posId, int128(withdraw), 0);
        _crashAndLiquidate(wide, posId);

        assertEq(wide.solvencyState().badDebt, splitBadDebt, "flip path booked different bad debt");
        assertEq(wide.solvencyState().badDebt, 0, "expected zero bad debt");
    }

    function test_adjustTaker_IncreaseThenWithdraw_KeepsTwoLegsAndAdmission() public {
        uint256 posId = _openTaker(int256(SIZE), 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _dropPool(INITIAL_INDEX * 905 / 1000);
        assertLt(perp.previewPosition(posId).unrealizedPnl, 0, "pre-increase loss");

        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));

        Position memory pos = position(perp, posId);
        assertTrue(pos.leg0.amount0 != 0 && pos.leg1.amount0 != 0, "increase should keep two legs");
        assertEq(int256(pos.leg0.amount0) + int256(pos.leg1.amount0), int256(pos.delta.amount0()), "legs sum");

        int256 withdraw = _minMarginDelta(posId, 0);
        if (withdraw < 0) _applyAdjust(posId, int128(withdraw), 0);
        assertTrue(perp.previewPosition(posId).meetsInitialMargin, "withdraw spent fill against loss");
    }

    function test_adjustTaker_Increase_OneSwapNotRoundTrip() public {
        uint256 posId = _openTaker(int256(SIZE), 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _dropPool(INITIAL_INDEX * 905 / 1000);

        Position memory before = position(perp, posId);
        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        vm.recordLogs();
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));
        SwapResult memory sr = _swapResultFromTakerAdjusted(vm.getRecordedLogs());

        assertEq(sr.delta.amount0(), int128(int256(SIZE)), "increase must swap only the add");
        assertEq(
            int256(position(perp, posId).delta.amount0()),
            int256(before.delta.amount0()) + int256(SIZE),
            "stored size grew by add only"
        );
    }

    function test_adjustTaker_Increase_SucceedsTowardBandAsOneSwap() public {
        uint256 posId = _openTaker(int256(SIZE), 80e6);
        updateBeacon(INITIAL_INDEX * 2);
        perp.touch();
        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));
        assertEq(int256(position(perp, posId).delta.amount0()), 2 * int256(SIZE));
    }

    function test_adjustTaker_PartialReduce_FavourableResidualDoesNotRaiseAdmission() public {
        uint256 posId = _openTaker(int256(SIZE), 55e6);
        updateBeacon(INITIAL_INDEX * 92 / 100);
        _dropPool(INITIAL_INDEX * 905 / 1000);
        int256 increaseDelta = _minMarginDelta(posId, int256(SIZE));
        _applyAdjust(posId, int128(increaseDelta), int256(SIZE));

        _applyAdjust(posId, 0, -int256(SIZE));
        Position memory pos = position(perp, posId);
        int256 gap = int256(pos.delta.amount1()) - int256(pos.leg0.amount1) - int256(pos.leg1.amount1);
        assertGe(gap, 0, "admissionGap must be non-negative");

        uint256 beforeBal = USDC.balanceOf(TAKER_1_HOLDER);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(posId, 0, -int256(pos.delta.amount0())));
        assertGt(USDC.balanceOf(TAKER_1_HOLDER), beforeBal, "full close must pay residual quote");
    }

    function test_adjustTaker_Flip_EmitsFoldedQuote() public {
        uint256 shortId = _openTaker(-int256(SIZE), SHORT_MARGIN);
        updateBeacon(INITIAL_INDEX * 108 / 100);
        _liftPool(INITIAL_INDEX * 104 / 100);
        int256 flipDelta = _minMarginDelta(shortId, 2 * int256(SIZE));
        vm.recordLogs();
        _applyAdjust(shortId, int128(flipDelta), 2 * int256(SIZE));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerAdjusted.selector) {
                (,,,,, int256 foldedQuote) =
                    abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256, int256));
                assertTrue(foldedQuote != 0, "flip must emit nonzero foldedQuote");
                return;
            }
        }
        revert("TakerAdjusted not found");
    }

    function _seedMaker(Perp market) internal {
        deal(USDC, MAKER_1_OPENER, 1000e6);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(market), 1000e6);
        market.openMaker(
            OpenMakerParams({
                holder: MAKER_1_HOLDER,
                margin: 1000e6,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _openTaker(int256 perpDelta, uint128 margin) internal returns (uint256) {
        return _openTakerOn(perp, perpDelta, margin);
    }

    function _openTakerOn(Perp market, int256 perpDelta, uint128 margin) internal returns (uint256 posId) {
        deal(USDC, TAKER_1_OPENER, margin);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(market), margin);
        posId = market.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _adjust(uint256 posId, int128 marginDelta, int256 perpDelta)
        internal
        pure
        returns (AdjustTakerParams memory)
    {
        return AdjustTakerParams({
            posId: posId,
            marginDelta: marginDelta,
            perpDelta: perpDelta,
            amt1Limit: perpDelta >= 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            maxTotalFee: type(uint256).max,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
    }

    function _applyAdjust(uint256 posId, int128 marginDelta, int256 perpDelta) internal {
        _applyAdjustOn(perp, posId, marginDelta, perpDelta);
    }

    function _applyAdjustOn(Perp market, uint256 posId, int128 marginDelta, int256 perpDelta) internal {
        if (marginDelta > 0) {
            deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
            vm.startPrank(TAKER_1_HOLDER);
            USDC.safeApprove(address(market), uint128(marginDelta));
        } else {
            vm.startPrank(TAKER_1_HOLDER);
        }
        market.adjustTaker(_adjust(posId, marginDelta, perpDelta));
        vm.stopPrank();
    }

    function _minMarginDelta(uint256 posId, int256 perpDelta) internal returns (int256) {
        return _minMarginDeltaOn(perp, posId, perpDelta);
    }

    function _minMarginDeltaOn(Perp market, uint256 posId, int256 perpDelta) internal returns (int256) {
        int256 lo = -int256(uint256(position(market, posId).margin));
        int256 hi = 500_000e6;
        for (uint256 i; i < 24; ++i) {
            int256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = true;
            if (mid > 0) {
                deal(USDC, TAKER_1_HOLDER, uint128(uint256(mid)));
                vm.startPrank(TAKER_1_HOLDER);
                USDC.safeApprove(address(market), uint128(uint256(mid)));
            } else {
                vm.startPrank(TAKER_1_HOLDER);
            }
            try market.adjustTaker(_adjust(posId, int128(mid), perpDelta)) {}
            catch {
                ok = false;
            }
            vm.stopPrank();
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid + 1;
        }
        return hi;
    }

    function _closeThenReopenKeepEquityOn(Perp market, uint256 posId, int256 reopenPerp)
        internal
        returns (uint256 newId, uint256 marginLeft)
    {
        int256 size = position(market, posId).delta.amount0();
        uint256 before = USDC.balanceOf(TAKER_1_HOLDER);
        vm.prank(TAKER_1_HOLDER);
        market.adjustTaker(_adjust(posId, 0, -size));
        uint256 refund = USDC.balanceOf(TAKER_1_HOLDER) - before;

        uint256 lo = MIN_OPENING_MARGIN;
        uint256 hi = refund + 200_000e6;
        if (hi < lo) hi = lo + 200_000e6;
        for (uint256 i; i < 20; ++i) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            deal(USDC, TAKER_1_HOLDER, mid);
            vm.startPrank(TAKER_1_HOLDER);
            USDC.safeApprove(address(market), mid);
            bool ok = true;
            try market.openTaker(
                OpenTakerParams({
                    holder: TAKER_1_HOLDER,
                    margin: uint128(mid),
                    perpDelta: reopenPerp,
                    amt1Limit: reopenPerp > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch {
                ok = false;
            }
            vm.stopPrank();
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid + 1;
        }
        deal(USDC, TAKER_1_HOLDER, hi);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(market), hi);
        newId = market.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: uint128(hi),
                perpDelta: reopenPerp,
                amt1Limit: reopenPerp > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
        marginLeft = position(market, newId).margin;
    }

    function _crashAndLiquidate(Perp market, uint256 posId) internal {
        updateBeacon(INITIAL_INDEX * 50 / 100);
        market.touch();
        if (!market.previewPosition(posId).liquidatable) {
            updateBeacon(INITIAL_INDEX * 20 / 100);
            market.touch();
        }
        require(market.previewPosition(posId).liquidatable, "not liquidatable");
        uint128 amount = uint128(position(market, posId).delta.amount0().abs());
        vm.prank(LIQUIDATOR);
        market.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, amount);
    }

    function _ammPrice(Perp market) internal view returns (uint256 ammPrice) {
        (,, ammPrice,) = market.poolState();
    }

    function _liftPool(uint256 targetIndex) internal {
        _liftPoolOn(perp, targetIndex);
    }

    function _liftPoolOn(Perp market, uint256 targetIndex) internal {
        while (_ammPrice(market) < targetIndex) {
            deal(USDC, TAKER_2_OPENER, ARB_MARGIN);
            vm.startPrank(TAKER_2_OPENER);
            USDC.safeApprove(address(market), ARB_MARGIN);
            try market.openTaker(
                OpenTakerParams({
                    holder: TAKER_2_HOLDER,
                    margin: ARB_MARGIN,
                    perpDelta: int256(SIZE),
                    amt1Limit: MAX_AMT1_IN,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch {
                vm.stopPrank();
                break;
            }
            vm.stopPrank();
        }
    }

    function _dropPool(uint256 targetIndex) internal {
        _dropPoolOn(perp, targetIndex);
    }

    function _dropPoolOn(Perp market, uint256 targetIndex) internal {
        while (_ammPrice(market) > targetIndex) {
            deal(USDC, TAKER_2_OPENER, ARB_MARGIN);
            vm.startPrank(TAKER_2_OPENER);
            USDC.safeApprove(address(market), ARB_MARGIN);
            try market.openTaker(
                OpenTakerParams({
                    holder: TAKER_2_HOLDER,
                    margin: ARB_MARGIN,
                    perpDelta: -int256(SIZE),
                    amt1Limit: MIN_AMT1_OUT,
                    maxTotalFee: type(uint256).max,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch {
                vm.stopPrank();
                break;
            }
            vm.stopPrank();
        }
    }

    function _swapResultFromTakerAdjusted(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerAdjusted.selector) {
                (,, sr,,,) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256, int256));
                return sr;
            }
        }
        revert("TakerAdjusted not found");
    }
}
