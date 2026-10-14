// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PublishedPositionState} from "../../utils/PublishedPositionState.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../Base.sol";
import {Vm} from "forge-std/Vm.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

/// @dev Verifies the lifecycle events carry the position owner and the action amount deltas, so the
/// indexer can attribute trades from logs alone (no tx-calldata decode). On opens the owner must be
/// the recorded position owner (the requested holder), NOT msg.sender -- opens may be funded by a
/// different caller.
contract EventDataTest is Base {
    function test_MakerOpened_carriesOwnerTicksLiquidity() public {
        // opener != holder proves the event records the holder, not msg.sender
        _advanceFunding();
        uint256 expectedPosId = perp.nextPosId();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, expectedPosId);
        vm.recordLogs();
        deal(USDC, users.maker2, MAKER_1_MARGIN);
        vm.prank(users.maker2);
        uint256 posId = perp.openMaker(maker1Params());

        Vm.Log[] memory logs = _checkedLogs(expectedPosId, publishedBefore);
        (, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerOpened.selector);
        assertTrue(ok, "MakerOpened emitted");
        assertEq(_posId(log), posId, "posId indexed");
        assertEq(_owner(log), users.maker1, "owner == holder");
        (int24 eLower, int24 eUpper, uint128 eLiq) = abi.decode(log.data, (int24, int24, uint128));
        assertEq(eLower, MAKER_1_TICK_LOWER, "tickLower");
        assertEq(eUpper, MAKER_1_TICK_UPPER, "tickUpper");
        assertEq(eLiq, MAKER_1_LIQUIDITY, "liquidity");
    }

    function test_TakerOpened_carriesOwnerAndMargin() public {
        openMaker1(); // liquidity for the swap

        _advanceFunding();
        uint256 expectedPosId = perp.nextPosId();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, expectedPosId);
        vm.recordLogs();
        deal(USDC, users.taker2, TAKER_1_MARGIN);
        vm.prank(users.taker2);
        uint256 posId = perp.openTaker(taker1Params());

        (, Vm.Log memory log, bool ok) =
            _logBySig(_checkedLogs(expectedPosId, publishedBefore), IPerp.TakerOpened.selector);
        assertTrue(ok, "TakerOpened emitted");
        assertEq(_posId(log), posId, "posId indexed");
        assertEq(_owner(log), users.taker1, "owner == holder");
        (uint128 eMargin, SwapResult memory sr) = abi.decode(log.data, (uint128, SwapResult));
        assertEq(eMargin, TAKER_1_MARGIN, "posted margin");
        assertEq(eMargin - uint128(uint256(sr.totalFeeAmt)), position(perp, posId).margin, "stored net of swap fees");
    }

    function test_MakerAdjusted_carriesOwnerAndDeltas() public {
        openMaker1();

        _advanceFunding();
        int128 marginDelta = 50e6;
        deal(USDC, users.maker1, uint128(marginDelta));

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.maker1);
        vm.recordLogs();
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, marginDelta));

        Vm.Log[] memory logs = _checkedLogs(posIds.maker1, publishedBefore);
        (uint256 ratesIdx,, bool ratesOk) = _logBySig(logs, IPerp.RatesAndEmasRefreshed.selector);
        (uint256 adjIdx, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerAdjusted.selector);
        assertTrue(ok, "MakerAdjusted emitted");
        assertTrue(ratesOk, "RatesAndEmasRefreshed emitted");
        assertLt(ratesIdx, adjIdx, "Rates log appears before MakerAdjusted");
        assertEq(_posId(log), posIds.maker1, "posId indexed");
        assertEq(_owner(log), users.maker1, "owner == holder");
        (int128 eMarginDelta, int128 eLiquidityDelta,,,, uint128 eMargin) =
            abi.decode(log.data, (int128, int128, int256, uint256, BalanceDelta, uint128));
        assertEq(eMarginDelta, marginDelta, "marginDelta");
        assertEq(eLiquidityDelta, int128(0), "liquidityDelta");
        assertEq(eMargin, position(perp, posIds.maker1).margin, "live post-action margin");
    }

    function test_TakerAdjusted_carriesOwnerAndMarginDelta() public {
        openMaker1();
        openTaker1();

        skip(1 hours);
        perp.touch();
        skip(1 hours);
        int128 marginDelta = 5e6;
        deal(USDC, users.taker1, uint128(marginDelta));

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.taker1);
        vm.recordLogs();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: marginDelta,
                perpDelta: 0,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        (, Vm.Log memory log, bool ok) =
            _logBySig(_checkedLogs(posIds.taker1, publishedBefore), IPerp.TakerAdjusted.selector);
        assertTrue(ok, "TakerAdjusted emitted");
        assertEq(_posId(log), posIds.taker1, "posId indexed");
        assertEq(_owner(log), users.taker1, "owner == holder");
        (int128 eMarginDelta,,,,,) = abi.decode(log.data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
        assertEq(eMarginDelta, marginDelta, "marginDelta");
    }

    function test_MakerClosed_EmitsZeroMargin() public {
        // Entirely below the spot: open posts perp, full removal returns it, residual amount0 nets to 0.
        uint256 posId = openMaker(
            OpenMakerParams({
                holder: users.maker1,
                margin: MAKER_1_MARGIN,
                tickLower: 36000,
                tickUpper: 36990,
                liquidity: 220_000_000,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        uint128 liq = perp.makerDetails(posId).liquidity;

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posId);
        vm.recordLogs();
        vm.prank(users.maker1);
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
        (,,,,, uint128 eMargin) = abi.decode(log.data, (int128, int128, int256, uint256, BalanceDelta, uint128));
        assertEq(eMargin, 0, "full close margin is post-payout 0");
    }

    function test_TakerClosed_EmitsZeroMargin() public {
        openMaker1();
        openTaker1();

        int128 closeDelta = -position(perp, posIds.taker1).delta.amount0();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.taker1);
        vm.recordLogs();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: 0,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                reduceOnly: true,
                deadline: EXPIRE_AFTER
            })
        );

        (, Vm.Log memory log, bool ok) =
            _logBySig(_checkedLogs(posIds.taker1, publishedBefore), IPerp.TakerClosed.selector);
        assertTrue(ok, "TakerClosed emitted");
        (,,,,, uint128 eMargin) = abi.decode(log.data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
        assertEq(eMargin, 0, "full close margin is post-payout 0");
    }

    function test_Liquidation_EmitsFeeRecipient() public {
        openMaker1();
        openTaker1();

        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();

        uint128 perpAmount = fullTakerAmount(posIds.taker1);

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.taker1);
        vm.recordLogs();
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        (, Vm.Log memory log, bool ok) =
            _logBySig(_checkedLogs(posIds.taker1, publishedBefore), IPerp.TakerLiquidated.selector);
        assertTrue(ok, "TakerLiquidated emitted");
        assertEq(_posId(log), posIds.taker1, "posId");
        assertEq(address(uint160(uint256(log.topics[2]))), users.liquidationFeeRecipient, "feeRecipient indexed");
    }

    /// @dev openTaker credits the opening deposit first so fee socialization sees it.
    /// SwapFeesRemovedFromMargin is therefore the last totalMargin-bearing event and matches storage.
    function test_OpenTaker_SwapFeeRemovalEmitsFinalTotalMargin() public {
        openMaker1();
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;

        uint256 expectedPosId = perp.nextPosId();
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, expectedPosId);
        vm.recordLogs();
        openTaker1();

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
        assertEq(feeTotalMargin, perp.solvencyState().totalMargin, "fee removal is the final totalMargin");

        (uint128 lastTotalMargin, bool found) = _lastTotalMargin(logs);
        assertTrue(found, "a totalMargin-bearing event was emitted");
        assertEq(lastTotalMargin, perp.solvencyState().totalMargin, "last totalMargin event matches storage");
    }

    function test_AdjustTaker_MarginOnly_EmitsNoSwapFeeRemoval() public {
        openMaker1();
        openTaker1();

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.taker1);
        vm.recordLogs();
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, -1e6));

        Vm.Log[] memory logs = _checkedLogs(posIds.taker1, publishedBefore);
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
        openMaker1();
        openTaker1();

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.taker1);
        vm.recordLogs();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: TAKER_1_PERP_DELTA / 4,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA / 4),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        Vm.Log[] memory logs = _checkedLogs(posIds.taker1, publishedBefore);
        (uint128 lastTotalMargin, bool found) = _lastTotalMargin(logs);
        assertTrue(found, "a totalMargin-bearing event was emitted");
        assertEq(lastTotalMargin, perp.solvencyState().totalMargin, "final totalMargin matches storage");
    }

    /// @dev Positive marginDelta is credited before the swap so fee socialization sees it.
    /// SwapFeesRemovedFromMargin is then the last totalMargin-bearing event.
    function test_AdjustTaker_DepositThenSwap_CreditsBeforeFeeRemoval() public {
        openMaker1();
        openTaker1();

        int128 marginDelta = 5e6;
        deal(USDC, users.taker1, uint128(marginDelta));
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.taker1);
        vm.recordLogs();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: marginDelta,
                perpDelta: TAKER_1_PERP_DELTA / 4,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA / 4),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        Vm.Log[] memory logs = _checkedLogs(posIds.taker1, publishedBefore);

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

    function _advanceFunding() internal {
        OpenMakerParams memory params = maker1Params();
        params.holder = users.maker2;
        openMaker(params);
        openTaker1();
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
