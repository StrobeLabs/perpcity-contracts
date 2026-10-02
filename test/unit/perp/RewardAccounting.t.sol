// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {MarketAccountingBase} from "../../utils/MarketAccountingBase.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Constants.sol";

contract RewardAccountingTest is MarketAccountingBase {
    using SafeTransferLib for address;

    function _insolvent(bool insured) internal {
        if (insured) {
            deal(USDC, address(this), 1000e6);
            USDC.safeApprove(address(perp), 1000e6);
            perp.donate(1000e6);
        }
        vm.mockCall(address(FUNDING), abi.encodeWithSelector(IFunding.funding.selector), abi.encode(int88(1000e18)));
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(AdjustMakerParams(makerId, 0, 0, 0, 0));
        skip(1 days);
        uint256 saved = vm.snapshotState();
        vm.mockCall(address(FEES), abi.encodeWithSelector(IFees.liqFee.selector), abi.encode(uint24(0)));
        uint256 beforeInsurance = perp.feeFund().insurance;
        perp.liquidateTaker(takerId, LIQUIDATION_FEE_RECIPIENT, uint128(uint256(TAKER_1_PERP_DELTA)));
        uint256 zeroFeeInsurance = perp.feeFund().insurance;
        uint128 zeroFeeDebt = perp.solvencyState().badDebt;
        assertLt(zeroFeeInsurance, beforeInsurance, "position is insolvent even without a reward");
        assertTrue(vm.revertToState(saved));
        vm.mockCall(address(FEES), abi.encodeWithSelector(IFees.liqFee.selector), abi.encode(uint24(0.01e6)));
        perp.liquidateTaker(takerId, LIQUIDATION_FEE_RECIPIENT, uint128(uint256(TAKER_1_PERP_DELTA)));
        assertEq(perp.solvencyState().badDebt, zeroFeeDebt, "reward must not inflate debt");
        assertEq(perp.feeFund().insurance, zeroFeeInsurance, "reward must not increase insurance consumption");
        assertEq(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT), 0, "insolvent position has no equity for a reward");
    }

    function test_insolventLiquidationCannotPayRewardFromInsurance() public {
        _insolvent(true);
    }

    function test_insolventLiquidationCannotCreateDebtForReward() public {
        _insolvent(false);
    }

    function _assertRewardCapped(uint128 amount) internal {
        Position memory beforePosition = perp.positions(takerId);
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        vm.mockCall(address(PRICING), abi.encodeWithSelector(IPricing.fairPrice.selector), abi.encode(25 * Q96));
        vm.mockCall(address(FEES), abi.encodeWithSelector(IFees.liqFee.selector), abi.encode(uint24(1e6)));
        vm.recordLogs();
        perp.liquidateTaker(takerId, LIQUIDATION_FEE_RECIPIENT, amount);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        SwapResult memory sr;
        bool foundSwap;
        bool foundReward;
        uint256 reward;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(perp)) continue;
            bytes32 topic = logs[i].topics[0];
            if (
                topic
                        == keccak256(
                            "TakerClosed(uint256,(int256,uint256,int256,uint256,uint256,uint256,uint256),int256,uint256)"
                        )
                    || topic
                        == keccak256(
                            "TakerAdjusted(uint256,(int256,uint256,int256,uint256,uint256,uint256,uint256),int256,uint256)"
                        )
            ) {
                (, sr,,) = abi.decode(logs[i].data, (uint256, SwapResult, int256, uint256));
                foundSwap = true;
            }
            if (topic == keccak256("TakerLiquidated(uint256,uint128,uint256)")) {
                (uint128 closedAmount, uint256 paid) = abi.decode(logs[i].data, (uint128, uint256));
                assertEq(closedAmount, amount);
                assertEq(uint256(logs[i].topics[1]), takerId);
                reward = paid;
                foundReward = true;
            }
        }
        assertTrue(foundSwap && foundReward);
        int256 remainingPerps = int256(beforePosition.delta.amount0()) + sr.delta.amount0();
        int256 beforeRewardMargin = int256(uint256(beforePosition.margin)) - sr.totalFeeAmt;
        int256 equity = beforeRewardMargin + beforePosition.delta.amount1() + sr.delta.amount1() + remainingPerps * 25;
        assertGt(equity, 0, "position has equity to pay a bounded reward");
        uint256 available = uint256(equity);
        if (remainingPerps != 0 && available > uint256(beforeRewardMargin)) available = uint256(beforeRewardMargin);
        uint256 nominal = uint256(amount) * 25;
        assertGt(nominal, available, "fixture must actually exercise capping");
        assertEq(reward, available);
        assertEq(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore, available);
        assertEq(perp.solvencyState().badDebt, 0);
        assertEq(USDC.balanceOf(address(perp)), _accounted());
        if (remainingPerps != 0) {
            Position memory afterPosition = perp.positions(takerId);
            assertEq(int256(uint256(afterPosition.margin)) + afterPosition.delta.amount1() + remainingPerps * 25, 0);
        }
    }

    function test_fullTakerRewardCappedAtRealizedEquity() public {
        _assertRewardCapped(uint128(uint256(TAKER_1_PERP_DELTA)));
    }

    function test_partialTakerRewardCappedAtRemainingEquity() public {
        _assertRewardCapped(uint128(uint256(TAKER_1_PERP_DELTA)) / 2);
    }
}
