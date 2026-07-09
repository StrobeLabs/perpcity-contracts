// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Events.sol";
import "../../../src/libraries/Structs.sol";

/// @dev Verifies the lifecycle events carry the position owner and the action amount deltas, so the
/// indexer can attribute trades from logs alone (no tx-calldata decode). The owner must be the NFT
/// owner (ownerOf), NOT msg.sender -- gasless/4337 trades route through a bundler/operator.
contract EventDataTest is Base {
    using SafeTransferLib for address;

    Perp internal perp;
    address internal operator = makeAddr("OPERATOR");

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );
    }

    function test_MakerOpened_carriesOwner() public {
        // opener != holder proves the event records the holder, not msg.sender
        vm.recordLogs();
        uint256 posId = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        (Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), MakerOpened.selector);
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
                holder: TAKER_1_HOLDER, margin: TAKER_1_MARGIN, perpDelta: TAKER_1_PERP_DELTA, amt1Limit: MAX_AMT1_IN
            })
        );
        vm.stopPrank();

        (Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), TakerOpened.selector);
        assertTrue(ok, "TakerOpened emitted");
        assertEq(_owner(log), TAKER_1_HOLDER, "owner == holder");
        (uint256 ePosId, uint128 eMargin,) = abi.decode(log.data, (uint256, uint128, SwapResult));
        assertEq(ePosId, posId, "posId");
        assertEq(eMargin, TAKER_1_MARGIN, "margin");
    }

    function test_MakerAdjusted_carriesOwnerAndDeltas_whenCalledByOperator() public {
        uint256 posId = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        // holder approves an operator; the operator (msg.sender) is NOT the owner
        vm.prank(MAKER_1_HOLDER);
        perp.approve(operator, posId);

        int128 marginDelta = 50e6;
        deal(USDC, operator, uint128(marginDelta));

        vm.recordLogs();
        vm.startPrank(operator);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(
            AdjustMakerParams({posId: posId, marginDelta: marginDelta, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );
        vm.stopPrank();

        (Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), MakerAdjusted.selector);
        assertTrue(ok, "MakerAdjusted emitted");
        assertEq(_owner(log), MAKER_1_HOLDER, "owner == holder, not operator");
        (uint256 ePosId, int128 eMarginDelta, int128 eLiquidityDelta) = abi.decode(log.data, (uint256, int128, int128));
        assertEq(ePosId, posId, "posId");
        assertEq(eMarginDelta, marginDelta, "marginDelta");
        assertEq(eLiquidityDelta, int128(0), "liquidityDelta");
    }

    function test_TakerAdjusted_carriesOwnerAndMarginDelta_whenCalledByOperator() public {
        _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER, margin: TAKER_1_MARGIN, perpDelta: TAKER_1_PERP_DELTA, amt1Limit: MAX_AMT1_IN
            })
        );
        vm.stopPrank();

        vm.prank(TAKER_1_HOLDER);
        perp.approve(operator, posId);

        int128 marginDelta = 5e6;
        deal(USDC, operator, uint128(marginDelta));

        vm.recordLogs();
        vm.startPrank(operator);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(
            AdjustTakerParams({posId: posId, marginDelta: marginDelta, perpDelta: 0, amt1Limit: MAX_AMT1_IN})
        );
        vm.stopPrank();

        (Vm.Log memory log, bool ok) = _logBySig(vm.getRecordedLogs(), TakerAdjusted.selector);
        assertTrue(ok, "TakerAdjusted emitted");
        assertEq(_owner(log), TAKER_1_HOLDER, "owner == holder, not operator");
        (uint256 ePosId, int128 eMarginDelta,,,) = abi.decode(log.data, (uint256, int128, SwapResult, int256, uint256));
        assertEq(ePosId, posId, "posId");
        assertEq(eMarginDelta, marginDelta, "marginDelta");
    }

    // ---- helpers ----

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
                maxAmt1In: MAX_AMT1_IN
            })
        );
        vm.stopPrank();
    }

    function _logBySig(Vm.Log[] memory logs, bytes32 sig) internal view returns (Vm.Log memory found, bool ok) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == sig) return (logs[i], true);
        }
    }

    function _owner(Vm.Log memory log) internal pure returns (address) {
        return address(uint160(uint256(log.topics[1])));
    }
}
