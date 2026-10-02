// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {MarketAccountingBase} from "../../utils/MarketAccountingBase.sol";
import {Vm} from "forge-std/Vm.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Constants.sol";

contract FeeAccountingTest is MarketAccountingBase {
    using SafeTransferLib for address;

    function test_swapDebtRepaymentKeepsCashAccounted() public {
        _createDebt();
        uint128 debtBefore = perp.solvencyState().badDebt;
        assertGt(debtBefore, 0, "real settlement creates debt");
        uint256 orphanBefore = USDC.balanceOf(address(perp)) - _accounted();
        deal(USDC, address(this), 100e6);
        USDC.safeApprove(address(perp), 100e6);
        perp.openTaker(OpenTakerParams(address(this), 100e6, TAKER_1_PERP_DELTA, MAX_AMT1_IN));
        assertLt(perp.solvencyState().badDebt, debtBefore, "swap fees retire debt");
        assertEq(
            USDC.balanceOf(address(perp)) - _accounted(),
            orphanBefore,
            "fees that retire debt must stay in totalMargin instead of becoming additional orphan cash"
        );
    }

    function _createDebt() internal {
        vm.mockCall(address(FUNDING), abi.encodeWithSelector(IFunding.funding.selector), abi.encode(int88(1000e18)));
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(AdjustMakerParams(makerId, 0, 0, 0, 0));
        skip(1 days);
        perp.liquidateTaker(takerId, LIQUIDATION_FEE_RECIPIENT, uint128(uint256(TAKER_1_PERP_DELTA)));
        vm.mockCall(address(FUNDING), abi.encodeWithSelector(IFunding.funding.selector), abi.encode(int88(0)));
        perp.touch();
    }

    function _swapEvent(bool opening) internal returns (SwapResult memory sr) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 signature = opening
            ? keccak256("TakerOpened(uint256,(int256,uint256,int256,uint256,uint256,uint256,uint256))")
            : keccak256("TakerAdjusted(uint256,(int256,uint256,int256,uint256,uint256,uint256,uint256),int256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == signature) {
                if (opening) (, sr) = abi.decode(logs[i].data, (uint256, SwapResult));
                else (, sr,,) = abi.decode(logs[i].data, (uint256, SwapResult, int256, uint256));
                return sr;
            }
        }
        revert("missing swap event");
    }

    function _assertDepositIncluded(bool opening) internal {
        _createDebt();
        deal(USDC, address(this), 300e6);
        USDC.safeApprove(address(perp), 300e6);
        uint256 id;
        if (!opening) id = perp.openTaker(OpenTakerParams(address(this), 100e6, TAKER_1_PERP_DELTA, MAX_AMT1_IN));
        SolvencyState memory beforeState = perp.solvencyState();
        FeeFund memory beforeFees = perp.feeFund();
        uint256 beforeCash = USDC.balanceOf(address(perp));
        vm.recordLogs();
        if (opening) perp.openTaker(OpenTakerParams(address(this), 100e6, TAKER_1_PERP_DELTA, MAX_AMT1_IN));
        else perp.adjustTaker(AdjustTakerParams(id, 100e6, TAKER_1_PERP_DELTA / 10, MAX_AMT1_IN));
        SwapResult memory sr = _swapEvent(opening);
        uint256 combined = sr.creatorFeeAmt + sr.protocolFeeAmt;
        uint256 base = uint256(beforeState.totalMargin) + 100e6 + beforeState.badDebt;
        uint256 haircut = (combined * beforeState.badDebt + base - 1) / base;
        if (haircut > beforeState.badDebt) haircut = beforeState.badDebt;
        uint256 insurancePayment = sr.insuranceFeeAmt;
        if (insurancePayment > beforeState.badDebt - haircut) insurancePayment = beforeState.badDebt - haircut;
        FeeFund memory afterFees = perp.feeFund();
        assertEq(perp.solvencyState().badDebt, beforeState.badDebt - haircut - insurancePayment);
        assertEq(
            uint256(afterFees.creatorFees) + afterFees.protocolFees - beforeFees.creatorFees - beforeFees.protocolFees,
            combined - haircut
        );
        assertEq(afterFees.insurance - beforeFees.insurance, sr.insuranceFeeAmt - insurancePayment);
        uint256 credited = combined - haircut + sr.insuranceFeeAmt - insurancePayment;
        assertEq(perp.solvencyState().totalMargin, beforeState.totalMargin + 100e6 - credited);
        assertEq(USDC.balanceOf(address(perp)), beforeCash + 100e6);
        assertEq(USDC.balanceOf(address(perp)), _accounted());
    }

    function test_openIncludesDepositInFeeSocialization() public {
        _assertDepositIncluded(true);
    }

    function test_adjustIncludesDepositInFeeSocialization() public {
        _assertDepositIncluded(false);
    }
}
