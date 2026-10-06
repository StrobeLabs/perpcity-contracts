// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PublishedPositionState} from "../../utils/PublishedPositionState.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

/// @dev Verifies the lifecycle events carry the position owner and the action amount deltas, so the
/// indexer can attribute trades from logs alone (no tx-calldata decode). On opens the owner must be
/// the recorded position owner (the requested holder), NOT msg.sender -- opens may be funded by a
/// different caller.
contract EventDataTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    Perp internal perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function test_MakerOpened_carriesOwnerMarginTicksLiquidityMark() public {
        // opener != holder proves the event records the holder, not msg.sender
        _advanceFunding();
        uint256 expectedPosId = perp.nextPosId();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, expectedPosId);
        vm.recordLogs();
        uint256 posId = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        Vm.Log[] memory logs = _checkedLogs(expectedPosId, publishedBefore);
        (, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerOpened.selector);
        assertTrue(ok, "MakerOpened emitted");
        assertEq(_posId(log), posId, "posId indexed");
        assertEq(_owner(log), MAKER_1_HOLDER, "owner == holder");
        (uint128 eMargin, int24 eLower, int24 eUpper, uint128 eLiq, uint256 eMark) =
            abi.decode(log.data, (uint128, int24, int24, uint128, uint256));
        assertEq(eMargin, MAKER_1_MARGIN, "posted margin");
        assertEq(eLower, MAKER_1_TICK_LOWER, "tickLower");
        assertEq(eUpper, MAKER_1_TICK_UPPER, "tickUpper");
        assertEq(eLiq, MAKER_1_LIQUIDITY, "liquidity");
        assertEq(eMark, perp.rates().lastMark, "markPrice X96");
    }

    function test_TakerOpened_carriesOwnerAndNetMargin() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER); // liquidity for the swap

        _advanceFunding();
        uint256 expectedPosId = perp.nextPosId();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, expectedPosId);
        vm.recordLogs();
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        (, Vm.Log memory log, bool ok) =
            _logBySig(_checkedLogs(expectedPosId, publishedBefore), IPerp.TakerOpened.selector);
        assertTrue(ok, "TakerOpened emitted");
        assertEq(_posId(log), posId, "posId indexed");
        assertEq(_owner(log), TAKER_1_HOLDER, "owner == holder");
        (uint128 eMargin, SwapResult memory sr) = abi.decode(log.data, (uint128, SwapResult));
        assertEq(eMargin, TAKER_1_MARGIN - uint128(uint256(sr.totalFeeAmt)), "post-fee netMargin");
        assertEq(eMargin, position(perp, posId).margin, "matches stored margin");
    }

    function test_MakerAdjusted_carriesOwnerAndDeltas() public {
        uint256 posId = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        _advanceFunding();
        int128 marginDelta = 50e6;
        deal(USDC, MAKER_1_HOLDER, uint128(marginDelta));

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: marginDelta,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        Vm.Log[] memory logs = _checkedLogs(posId, publishedBefore);
        (uint256 ratesIdx,, bool ratesOk) = _logBySig(logs, IPerp.RatesAndEmasRefreshed.selector);
        (uint256 adjIdx, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerAdjusted.selector);
        assertTrue(ok, "MakerAdjusted emitted");
        assertTrue(ratesOk, "RatesAndEmasRefreshed emitted");
        assertLt(ratesIdx, adjIdx, "Rates log appears before MakerAdjusted");
        assertEq(_posId(log), posId, "posId indexed");
        assertEq(_owner(log), MAKER_1_HOLDER, "owner == holder");
        (int128 eMarginDelta, int128 eLiquidityDelta,,,,,,, uint128 eMargin) =
            abi.decode(log.data, (int128, int128, int256, uint256, uint256, uint256, BalanceDelta, int256, uint128));
        assertEq(eMarginDelta, marginDelta, "marginDelta");
        assertEq(eLiquidityDelta, int128(0), "liquidityDelta");
        assertEq(eMargin, position(perp, posId).margin, "live post-action margin");
    }

    function test_TakerAdjusted_carriesOwnerAndMarginDelta() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        skip(1 hours);
        perp.touch();
        skip(1 hours);
        int128 marginDelta = 5e6;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: marginDelta,
                perpDelta: 0,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        (, Vm.Log memory log, bool ok) = _logBySig(_checkedLogs(posId, publishedBefore), IPerp.TakerAdjusted.selector);
        assertTrue(ok, "TakerAdjusted emitted");
        assertEq(_posId(log), posId, "posId indexed");
        assertEq(_owner(log), TAKER_1_HOLDER, "owner == holder");
        (int128 eMarginDelta,,,,,) = abi.decode(log.data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
        assertEq(eMarginDelta, marginDelta, "marginDelta");
    }

    function test_MakerClosed_EmitsZeroMargin() public {
        // Entirely below the spot: open posts perp, full removal returns it, residual amount0 nets to 0.
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 posId = perp.openMaker(
            OpenMakerParams({
                holder: MAKER_1_HOLDER,
                margin: MAKER_1_MARGIN,
                tickLower: 36000,
                tickUpper: 36990,
                liquidity: 220_000_000,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
        uint128 liq = perp.makerDetails(posId).liquidity;

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -int128(liq),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        (, Vm.Log memory log, bool ok) = _logBySig(_checkedLogs(posId, publishedBefore), IPerp.MakerClosed.selector);
        assertTrue(ok, "MakerClosed emitted");
        (,,,,,,,, uint128 eMargin) =
            abi.decode(log.data, (int128, int128, int256, uint256, uint256, uint256, BalanceDelta, int256, uint128));
        assertEq(eMargin, 0, "full close margin is post-payout 0");
    }

    function test_TakerClosed_EmitsZeroMargin() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        int128 closeDelta = -position(perp, posId).delta.amount0();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: 0,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                reduceOnly: true,
                deadline: EXPIRE_AFTER
            })
        );

        (, Vm.Log memory log, bool ok) = _logBySig(_checkedLogs(posId, publishedBefore), IPerp.TakerClosed.selector);
        assertTrue(ok, "TakerClosed emitted");
        (,,,,, uint128 eMargin) = abi.decode(log.data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
        assertEq(eMargin, 0, "full close margin is post-payout 0");
    }

    function test_Liquidation_EmitsFeeRecipient() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 takerId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();

        address feeRecipient = makeAddr("altFeeRecipient");
        uint128 perpAmount = uint128(int256(position(perp, takerId).delta.amount0()).abs());

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, takerId);
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerId, feeRecipient, perpAmount);

        (, Vm.Log memory log, bool ok) =
            _logBySig(_checkedLogs(takerId, publishedBefore), IPerp.TakerLiquidated.selector);
        assertTrue(ok, "TakerLiquidated emitted");
        assertEq(_posId(log), takerId, "posId");
        assertEq(address(uint160(uint256(log.topics[2]))), feeRecipient, "feeRecipient indexed");
    }

    /// @dev openTaker credits the opening deposit first so fee socialization sees it.
    /// SwapFeesRemovedFromMargin is therefore the last totalMargin-bearing event and matches storage.
    function test_OpenTaker_SwapFeeRemovalEmitsFinalTotalMargin() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;

        uint256 expectedPosId = perp.nextPosId();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, expectedPosId);
        vm.recordLogs();
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        Vm.Log[] memory logs = _checkedLogs(expectedPosId, publishedBefore);

        (uint256 marginIdx, Vm.Log memory marginLog, bool marginOk) = _logBySig(logs, IPerp.MarginTransferred.selector);
        assertTrue(marginOk, "MarginTransferred emitted");
        (, uint128 depositTotalMargin) = abi.decode(marginLog.data, (int128, uint128));
        assertEq(depositTotalMargin, totalMarginBefore + TAKER_1_MARGIN, "deposit credited before fee removal");

        (uint256 feeIdx, Vm.Log memory feeLog, bool feeOk) = _logBySig(logs, IPerp.SwapFeesRemovedFromMargin.selector);
        assertTrue(feeOk, "SwapFeesRemovedFromMargin emitted");
        (uint256 feeAmount, uint128 feeTotalMargin) = abi.decode(feeLog.data, (uint256, uint128));
        assertGt(feeIdx, marginIdx, "deposit precedes fee removal");

        (, Vm.Log memory openLog,) = _logBySig(logs, IPerp.TakerOpened.selector);
        (, SwapResult memory sr) = abi.decode(openLog.data, (uint128, SwapResult));
        assertEq(feeAmount, sr.feeFundFeeAmt, "margin debit is live fee-fund claims");
        assertEq(
            sr.badDebtRepaid,
            sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt - sr.feeFundFeeAmt,
            "badDebtRepaid is the socialized remainder"
        );
        assertEq(feeTotalMargin, perp.solvencyState().totalMargin, "fee removal is the final totalMargin");

        (uint128 lastTotalMargin, bool found) = _lastTotalMargin(logs);
        assertTrue(found, "a totalMargin-bearing event was emitted");
        assertEq(lastTotalMargin, perp.solvencyState().totalMargin, "last totalMargin event matches storage");
    }

    function test_AdjustTaker_MarginOnly_EmitsNoSwapFeeRemoval() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: -1e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        Vm.Log[] memory logs = _checkedLogs(posId, publishedBefore);
        (,, bool ok) = _logBySig(logs, IPerp.SwapFeesRemovedFromMargin.selector);
        assertFalse(ok, "no fee-removal event without a swap");
        // the margin-only path still ends with an accurate IPerp.MarginTransferred
        (, Vm.Log memory marginLog,) = _logBySig(logs, IPerp.MarginTransferred.selector);
        (, uint128 totalMargin) = abi.decode(marginLog.data, (int128, uint128));
        assertEq(totalMargin, perp.solvencyState().totalMargin, "final totalMargin matches storage");
    }

    /// @dev adjustTaker removes fees before its MarginTransferred; the consumer rule "last
    /// totalMargin-bearing event is the final total" must hold there too.
    function test_AdjustTaker_WithSwap_LastTotalMarginEventMatchesStorage() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: TAKER_1_PERP_DELTA / 4,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA / 4),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        Vm.Log[] memory logs = _checkedLogs(posId, publishedBefore);
        (uint128 lastTotalMargin, bool found) = _lastTotalMargin(logs);
        assertTrue(found, "a totalMargin-bearing event was emitted");
        assertEq(lastTotalMargin, perp.solvencyState().totalMargin, "final totalMargin matches storage");
    }

    /// @dev Positive marginDelta is credited before the swap so fee socialization sees it.
    /// SwapFeesRemovedFromMargin is then the last totalMargin-bearing event.
    function test_AdjustTaker_DepositThenSwap_CreditsBeforeFeeRemoval() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: TAKER_1_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        int128 marginDelta = 5e6;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: marginDelta,
                perpDelta: TAKER_1_PERP_DELTA / 4,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA / 4),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        Vm.Log[] memory logs = _checkedLogs(posId, publishedBefore);

        (uint256 marginIdx, Vm.Log memory marginLog, bool marginOk) = _logBySig(logs, IPerp.MarginTransferred.selector);
        assertTrue(marginOk, "MarginTransferred emitted");
        (int128 loggedDelta, uint128 depositTotalMargin) = abi.decode(marginLog.data, (int128, uint128));
        assertEq(loggedDelta, marginDelta, "deposit delta");
        assertEq(depositTotalMargin, totalMarginBefore + uint128(marginDelta), "deposit credited before fee removal");

        (uint256 feeIdx, Vm.Log memory feeLog, bool feeOk) = _logBySig(logs, IPerp.SwapFeesRemovedFromMargin.selector);
        assertTrue(feeOk, "SwapFeesRemovedFromMargin emitted");
        (uint256 feeAmount, uint128 feeTotalMargin) = abi.decode(feeLog.data, (uint256, uint128));
        assertGt(feeIdx, marginIdx, "deposit precedes fee removal");

        (, Vm.Log memory adjLog,) = _logBySig(logs, IPerp.TakerAdjusted.selector);
        (, SwapResult memory sr,,,,) =
            abi.decode(adjLog.data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
        assertEq(feeAmount, sr.feeFundFeeAmt, "margin debit is live fee-fund claims");
        assertEq(
            sr.badDebtRepaid,
            sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt - sr.feeFundFeeAmt,
            "badDebtRepaid is the socialized remainder"
        );
        assertEq(feeTotalMargin, perp.solvencyState().totalMargin, "fee removal is the final totalMargin");

        (uint128 lastTotalMargin, bool found) = _lastTotalMargin(logs);
        assertTrue(found, "a totalMargin-bearing event was emitted");
        assertEq(lastTotalMargin, perp.solvencyState().totalMargin, "last totalMargin event matches storage");
    }

    // ---- helpers ----

    function _lastTotalMargin(Vm.Log[] memory logs) internal view returns (uint128 totalMargin, bool found) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(perp)) continue;
            if (logs[i].topics[0] == IPerp.MarginTransferred.selector) {
                (, totalMargin) = abi.decode(logs[i].data, (int128, uint128));
                found = true;
            } else if (logs[i].topics[0] == IPerp.SwapFeesRemovedFromMargin.selector) {
                (, totalMargin) = abi.decode(logs[i].data, (uint256, uint128));
                found = true;
            }
        }
    }

    function _openMaker(address opener, address holder, int24 tickLower, int24 tickUpper)
        internal
        returns (uint256 posId)
    {
        deal(USDC, opener, MAKER_1_MARGIN);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: MAKER_1_MARGIN,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: MAKER_1_LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _advanceFunding() internal {
        _openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();
        skip(1 hours);
        perp.touch();
        skip(1 hours);
        perp.touch();
        assertNotEq(perp.cumulatives().fundingX96, 0, "nonzero funding checkpoint fixture");
    }

    function _checkedLogs(uint256 posId, PublishedPositionState.State memory beforeState)
        internal
        returns (Vm.Log[] memory logs)
    {
        logs = vm.getRecordedLogs();
        PublishedPositionState.check(perp, posId, beforeState, logs);
    }

    function _logBySig(Vm.Log[] memory logs, bytes32 sig)
        internal
        view
        returns (uint256 idx, Vm.Log memory found, bool ok)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == sig) return (i, logs[i], true);
        }
    }

    function _posId(Vm.Log memory log) internal pure returns (uint256) {
        return uint256(log.topics[1]);
    }

    function _owner(Vm.Log memory log) internal pure returns (address) {
        return address(uint160(uint256(log.topics[2])));
    }
}
