// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Vm} from "forge-std/Vm.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

/// @dev Public-operation reproductions and desired-behavior regressions. The two `test_desired*` tests
/// intentionally fail on the reviewed implementation; the two `test_reproduces*` tests confirm the concerns.
contract MakerRoundingConcernsTest is Base {
    using SafeTransferLib for address;

    uint128 internal constant SMALL_LIQUIDITY = 1000;
    uint128 internal constant SUPPORT_LIQUIDITY = 2e15;

    struct ClampingEvidence {
        uint256 targetId;
        uint256 supportId;
        uint256 supportRecordedContribution;
        PhysicalCapacity initial;
        PhysicalCapacity afterRoundTrips;
        PhysicalCapacity afterRemoval;
    }

    Perp internal perp;

    /// @dev Confirms recorded fractional depth is lost, executable depth remains, and the blocker causes rejection.
    function test_reproducesClamping_OneAtomLongBlocksOtherwiseSuccessfulMakerLiquidation() public {
        ClampingEvidence memory e = _clampingBook();
        assertGt(e.supportRecordedContribution, 0, "the surviving maker originally contributed recorded depth");
        assertEq(e.afterRoundTrips.longCloseX64, e.initial.longCloseX64, "round trips restore recorded depth");
        assertEq(e.afterRemoval.longCloseX64, 0, "removal clamps the shared bucket to zero");
        emit log_named_uint("survivor recorded contribution in X64", e.supportRecordedContribution);
        _assertLiquidationWithoutBlocker(e.targetId);

        uint256 blockerId = _long(1);
        _assertSurvivorCanCloseBlocker(e.supportId);
        Position memory targetBefore = perp.positions(e.targetId);
        FundingState memory fundingBefore = perp.fundingState();
        (int24 tickBefore, uint160 priceBefore,, uint128 liquidityBefore) = perp.poolState();
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.liquidateMaker(e.targetId, LIQUIDATION_FEE_RECIPIENT, SMALL_LIQUIDITY);

        assertEq(perp.makerDetails(e.targetId).liquidity, SMALL_LIQUIDITY, "removal rolls back");
        assertEq(abi.encode(perp.positions(e.targetId)), abi.encode(targetBefore), "position rolls back");
        assertEq(abi.encode(perp.fundingState()), abi.encode(fundingBefore), "funding rolls back");
        (int24 tickAfter, uint160 priceAfter,, uint128 liquidityAfter) = perp.poolState();
        assertEq(tickAfter, tickBefore);
        assertEq(priceAfter, priceBefore);
        assertEq(liquidityAfter, liquidityBefore);
        assertEq(perp.positions(blockerId).delta.amount0(), 1, "blocker remains active");
    }

    /// @dev Fails with LongCloseCapacityExceeded although the surviving range can physically close the blocker.
    function test_desiredMakerLiquidation_SucceedsWhenSurvivingLiquidityCoversOneAtomLong() public {
        ClampingEvidence memory e = _clampingBook();
        _assertLiquidationWithoutBlocker(e.targetId);
        _long(1);
        _assertSurvivorCanCloseBlocker(e.supportId);

        perp.liquidateMaker(e.targetId, LIQUIDATION_FEE_RECIPIENT, SMALL_LIQUIDITY);
        assertEq(perp.makerDetails(e.targetId).liquidity, 0);
    }

    /// @dev Confirms a one-atom taker delays loss recognition and permits a larger intervening payout.
    function test_reproducesMakerDust_DeficitWaitsForSecondLiquidationAndChangesPayout() public {
        uint256 targetId = _parkedDeficit();
        Position memory dust = perp.positions(targetId);
        assertEq(dust.delta.amount0(), -1, "one-atom short survives full maker liquidation");
        assertEq(dust.margin, 0, "negative cash is folded into the quote leg");
        assertLt(dust.delta.amount1(), -1e6, "the tiny perp record carries a material quote deficit");
        assertEq(perp.makerDetails(targetId).liquidity, 0);
        assertEq(perp.positionOwner(targetId), MAKER_1_HOLDER);
        assertTrue(perp.previewPosition(targetId).liquidatable);
        assertLt(perp.previewPosition(targetId).equity, -1e6);
        assertEq(perp.solvencyState().badDebt, 0, "maker liquidation has not recognized this loss");
        emit log_named_int("parked quote deficit in USDC atoms", dust.delta.amount1());
        emit log_named_int("parked equity in USDC atoms", perp.previewPosition(targetId).equity);

        uint256 claimId = _long(1);
        uint256 snapshot = vm.snapshotState();
        uint256 balanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        _close(claimId);
        uint256 paidBeforeRecognition = USDC.balanceOf(TAKER_1_HOLDER) - balanceBefore;
        assertEq(perp.solvencyState().badDebt, 0);
        assertTrue(vm.revertToState(snapshot));

        _closeDustAndAssertAccounting(targetId);
        balanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        _close(claimId);
        uint256 paidAfterRecognition = USDC.balanceOf(TAKER_1_HOLDER) - balanceBefore;
        assertGt(paidBeforeRecognition, paidAfterRecognition, "earlier payout avoids the pending loss's haircut");
        emit log_named_uint("payout before dust settlement", paidBeforeRecognition);
        emit log_named_uint("payout after dust settlement", paidAfterRecognition);
    }

    /// @dev Fails because full maker liquidation leaves the deficit unrecorded and keeps the dust position active.
    function test_desiredMakerLiquidation_ClosesDustAndRecognizesDeficitInSameCall() public {
        uint256 targetId = _parkedDeficit();
        assertGt(perp.solvencyState().badDebt, 0, "full maker liquidation must recognize the uninsured dust deficit");
        assertEq(perp.positionOwner(targetId), address(0), "full maker liquidation must close the dust position");
    }

    function _clampingBook() internal returns (ClampingEvidence memory e) {
        // sqrt(1 + 3 / Q96) initializes one raw sqrt-price unit above tick zero.
        _market(Q96 + 3);
        vm.recordLogs();
        uint256 dominantId = _maker(MAKER_1_HOLDER, 0, 30, 2e16, 100e12);
        e.targetId = _maker(MAKER_2_HOLDER, 0, 30, SMALL_LIQUIDITY, MIN_OPENING_MARGIN);
        PhysicalCapacity memory beforeSupport = _lastCapacity(vm.getRecordedLogs());
        vm.recordLogs();
        e.supportId = _maker(PERP_OWNER, 0, 30, SUPPORT_LIQUIDITY, 10e12);
        e.initial = _lastCapacity(vm.getRecordedLogs());
        e.supportRecordedContribution = e.initial.longCloseX64 - beforeSupport.longCloseX64;
        (, uint160 startingPrice,,) = perp.poolState();

        vm.recordLogs();
        for (uint256 i; i < 22; ++i) {
            _close(_long(1));
        }
        e.afterRoundTrips = _lastCapacity(vm.getRecordedLogs());
        assertEq(perp.openInterest().long, 0);
        assertEq(perp.openInterest().short, 0);
        (, uint160 endingPrice,,) = perp.poolState();
        assertGt(endingPrice, startingPrice, "round trips create real price drift");

        vm.recordLogs();
        _remove(dominantId);
        e.afterRemoval = _lastCapacity(vm.getRecordedLogs());
        assertEq(perp.makerDetails(e.supportId).liquidity, SUPPORT_LIQUIDITY);

        // The small maker's fractional short exposure pays funding under production modules.
        _index(MAX_INDEX_X96, 1 hours);
        skip(2 weeks);
        perp.touch();
        assertLt(perp.previewPosition(e.targetId).settledMargin, 0, "target is insolvent before either branch");
        assertTrue(perp.previewPosition(e.targetId).liquidatable);
    }

    function _assertLiquidationWithoutBlocker(uint256 targetId) internal {
        uint256 snapshot = vm.snapshotState();
        perp.liquidateMaker(targetId, LIQUIDATION_FEE_RECIPIENT, SMALL_LIQUIDITY);
        assertEq(perp.makerDetails(targetId).liquidity, 0, "same target liquidates without blocker");
        assertTrue(vm.revertToState(snapshot));
    }

    function _assertSurvivorCanCloseBlocker(uint256 supportId) internal view {
        (, uint160 price,,) = perp.poolState();
        Maker memory support = perp.makerDetails(supportId);
        // The target's removal leaves this range active. No other boundary or word boundary lies before tick 0.
        uint256 executable = SqrtPriceMath.getAmount0Delta(
            TickMath.getSqrtPriceAtTick(support.tickLower), price, support.liquidity, false
        );
        assertGe(executable, 1, "surviving V4 range can close the one-atom long");
    }

    function _parkedDeficit() internal returns (uint256 targetId) {
        _market(INITIAL_INDEX);
        targetId = _maker(MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY, MAKER_1_MARGIN);
        _maker(MAKER_2_HOLDER, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, MAKER_2_LIQUIDITY, MAKER_2_MARGIN);
        uint256 traderId = _long(TAKER_1_PERP_DELTA);
        _index(INITIAL_INDEX * 3 / 2, 1 hours);
        skip(2 weeks);
        perp.touch();
        // Restore the execution band, then close the trader: the book returns, but the maker's funding loss remains.
        _index(INITIAL_INDEX, 1 hours);
        _close(traderId);
        PositionPreview memory preview = perp.previewPosition(targetId);
        assertTrue(preview.liquidatable);
        assertLt(preview.settledMargin, 0);
        assertLt(preview.equity, -int256(uint256(perp.feeFund().insurance)), "loss exceeds available insurance");
        assertEq(perp.solvencyState().badDebt, 0);
        perp.liquidateMaker(targetId, LIQUIDATION_FEE_RECIPIENT, MAKER_1_LIQUIDITY);
    }

    function _closeDustAndAssertAccounting(uint256 targetId) internal {
        PositionPreview memory preview = perp.previewPosition(targetId);
        int256 quote = perp.positions(targetId).delta.amount1();
        uint256 insuranceBefore = perp.feeFund().insurance;
        uint256 marginBefore = perp.solvencyState().totalMargin;
        vm.recordLogs();
        perp.liquidateTaker(targetId, LIQUIDATION_FEE_RECIPIENT, 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        SwapResult memory sr;
        uint256 recordedDeficit;
        uint256 consumedInsurance;
        bool sawClose;
        bool sawDebt;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(perp)) continue;
            if (logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (,, sr,,) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256));
                sawClose = true;
            } else if (logs[i].topics[0] == IPerp.BadDebtAccounted.selector) {
                (recordedDeficit, consumedInsurance,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint128));
                sawDebt = true;
            }
        }
        assertTrue(sawClose, "dust emits a terminal close");
        assertTrue(sawDebt, "second liquidation records the loss");
        assertEq(sr.delta.amount0(), 1, "the dust fills in this reproduction");
        uint256 expectedDeficit = uint256(-(preview.settledMargin + quote + sr.delta.amount1() - sr.totalFeeAmt));
        assertEq(recordedDeficit, expectedDeficit, "deficit includes quote loss and actual closing costs");
        assertEq(consumedInsurance, insuranceBefore + sr.insuranceFeeAmt);
        assertEq(perp.solvencyState().badDebt, expectedDeficit - consumedInsurance);
        assertEq(perp.solvencyState().totalMargin, marginBefore + consumedInsurance - sr.feeFundFeeAmt);
        assertEq(perp.feeFund().insurance, 0);
        assertEq(perp.positionOwner(targetId), address(0));
        assertEq(perp.positions(targetId).delta.amount0(), 0);
        assertEq(perp.openInterest().short, 0);
    }

    function _lastCapacity(Vm.Log[] memory logs) internal view returns (PhysicalCapacity memory capacity) {
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == IPerp.PhysicalCapacityUpdated.selector) {
                capacity = abi.decode(logs[i].data, (PhysicalCapacity));
                found = true;
            }
        }
        assertTrue(found, "capacity event must be present");
    }

    function _market(uint256 index) internal {
        updateBeacon(index);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function _maker(address holder, int24 lower, int24 upper, uint128 liquidity, uint128 margin)
        internal
        returns (uint256 id)
    {
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        id = perp.openMaker(
            OpenMakerParams(holder, margin, lower, upper, liquidity, MAX_AMT0_IN, MAX_AMT1_IN, type(uint64).max)
        );
        vm.stopPrank();
    }

    function _long(int256 amount) internal returns (uint256 id) {
        deal(USDC, TAKER_1_HOLDER, 100e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 100e6);
        id = perp.openTaker(
            OpenTakerParams(TAKER_1_HOLDER, 10e6, amount, MAX_AMT1_IN, type(uint256).max, type(uint64).max)
        );
        vm.stopPrank();
    }

    function _close(uint256 id) internal {
        int256 closeDelta = -int256(perp.positions(id).delta.amount0());
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(AdjustTakerParams(id, 0, closeDelta, 0, type(uint256).max, true, type(uint64).max));
    }

    function _remove(uint256 id) internal {
        int128 liquidityDelta = -int128(perp.makerDetails(id).liquidity);
        vm.prank(perp.positionOwner(id));
        perp.adjustMaker(AdjustMakerParams(id, 0, liquidityDelta, 0, 0, type(uint64).max));
    }

    function _index(uint256 index, uint256 elapsed) internal {
        updateBeacon(index);
        perp.touch();
        skip(elapsed);
        perp.touch();
    }
}
