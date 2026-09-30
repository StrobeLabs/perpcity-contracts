// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

/// @dev Verifies the lifecycle events carry the position owner and the action amount deltas, so the
/// indexer can attribute trades from logs alone (no tx-calldata decode). On opens the owner must be
/// the recorded position owner (the requested holder), NOT msg.sender -- opens may be funded by a
/// different caller.
contract EventDataTest is Base {
    using SafeTransferLib for address;

    Perp internal perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function test_MakerOpened_carriesOwner() public {
        // opener != holder proves the event records the holder, not msg.sender
        vm.recordLogs();
        uint256 posId = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        (, Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), IPerp.MakerOpened.selector);
        assertTrue(ok, "MakerOpened emitted");
        assertEq(_owner(log), MAKER_1_HOLDER, "owner == holder");
        assertEq(abi.decode(log.data, (uint256)), posId, "posId in data");
    }

    function test_TakerOpened_carriesOwnerAndMargin() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER); // liquidity for the swap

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

        (, Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), IPerp.TakerOpened.selector);
        assertTrue(ok, "TakerOpened emitted");
        assertEq(_owner(log), TAKER_1_HOLDER, "owner == holder");
        (uint256 ePosId, uint128 eMargin,) = abi.decode(log.data, (uint256, uint128, SwapResult));
        assertEq(ePosId, posId, "posId");
        assertEq(eMargin, TAKER_1_MARGIN, "margin");
    }

    function test_MakerAdjusted_carriesOwnerAndDeltas() public {
        uint256 posId = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        int128 marginDelta = 50e6;
        deal(USDC, MAKER_1_HOLDER, uint128(marginDelta));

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

        (, Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), IPerp.MakerAdjusted.selector);
        assertTrue(ok, "MakerAdjusted emitted");
        assertEq(_owner(log), MAKER_1_HOLDER, "owner == holder");
        (uint256 ePosId, int128 eMarginDelta, int128 eLiquidityDelta) = abi.decode(log.data, (uint256, int128, int128));
        assertEq(ePosId, posId, "posId");
        assertEq(eMarginDelta, marginDelta, "marginDelta");
        assertEq(eLiquidityDelta, int128(0), "liquidityDelta");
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

        int128 marginDelta = 5e6;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));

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

        (, Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), IPerp.TakerAdjusted.selector);
        assertTrue(ok, "TakerAdjusted emitted");
        assertEq(_owner(log), TAKER_1_HOLDER, "owner == holder");
        (uint256 ePosId, int128 eMarginDelta,,,,) =
            abi.decode(log.data, (uint256, int128, SwapResult, int256, uint256, int256));
        assertEq(ePosId, posId, "posId");
        assertEq(eMarginDelta, marginDelta, "marginDelta");
    }

    /// @dev openTaker credits the opening deposit first so fee socialization sees it.
    /// SwapFeesRemovedFromMargin is therefore the last totalMargin-bearing event and matches storage.
    function test_OpenTaker_SwapFeeRemovalEmitsFinalTotalMargin() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;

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

        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 marginIdx, Vm.Log memory marginLog, bool marginOk) = _logBySig(logs, IPerp.MarginTransferred.selector);
        assertTrue(marginOk, "MarginTransferred emitted");
        (, uint128 depositTotalMargin) = abi.decode(marginLog.data, (int128, uint128));
        assertEq(depositTotalMargin, totalMarginBefore + TAKER_1_MARGIN, "deposit credited before fee removal");

        (uint256 feeIdx, Vm.Log memory feeLog, bool feeOk) = _logBySig(logs, IPerp.SwapFeesRemovedFromMargin.selector);
        assertTrue(feeOk, "SwapFeesRemovedFromMargin emitted");
        (uint256 feeAmount, uint128 feeTotalMargin) = abi.decode(feeLog.data, (uint256, uint128));
        assertGt(feeIdx, marginIdx, "deposit precedes fee removal");

        (, Vm.Log memory openLog,) = _logBySig(logs, IPerp.TakerOpened.selector);
        (,, SwapResult memory sr) = abi.decode(openLog.data, (uint256, uint128, SwapResult));
        assertEq(feeAmount, sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt, "non-LP fee sum");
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

        Vm.Log[] memory logs = vm.getRecordedLogs();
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

        Vm.Log[] memory logs = vm.getRecordedLogs();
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

        Vm.Log[] memory logs = vm.getRecordedLogs();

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
        (,, SwapResult memory sr,,,) = abi.decode(adjLog.data, (uint256, int128, SwapResult, int256, uint256, int256));
        assertEq(feeAmount, sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt, "non-LP fee sum");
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

    function _logBySig(Vm.Log[] memory logs, bytes32 sig)
        internal
        view
        returns (uint256 idx, Vm.Log memory found, bool ok)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == sig) return (i, logs[i], true);
        }
    }

    function _owner(Vm.Log memory log) internal pure returns (address) {
        return address(uint160(uint256(log.topics[1])));
    }
}
