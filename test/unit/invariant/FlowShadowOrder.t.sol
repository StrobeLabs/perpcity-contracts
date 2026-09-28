// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdError} from "forge-std/StdError.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees, FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {StdAssertions} from "forge-std/StdAssertions.sol";

/// @dev External wrapper so `vm.expectRevert` sees the underflow at a deeper call frame.
contract UnderflowProbe {
    function sub(uint256 a, uint256 b) external pure returns (uint256) {
        return a - b;
    }
}

/// @dev Issue-371 FlowAccounting false positive: at totalMargin == 0 with bad debt smaller than the
/// closing insurance fee, liquidateTaker credits consumed insurance into totalMargin before debiting
/// live swap fees. The old shadow subtracted fees first and underflowed from margin 0.
contract FlowShadowOrderTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    uint128 internal constant MIN_KEPT_MARGIN = MIN_OPENING_MARGIN + 1;

    Perp internal perp;
    UnderflowProbe internal underflowProbe;
    uint256 internal makerPosId;
    uint256 internal takerPosId;
    uint256 internal taker2PosId;

    function setUp() public override {
        super.setUp();
        underflowProbe = new UnderflowProbe();

        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);

        Modules memory zeroFeeModules = modules;
        zeroFeeModules.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                zeroFeeModules,
                EMA_WINDOW,
                LATENCY,
                bytes32("shadow-order"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        // Second long shares maker capacity; keep margin thin so fee-matching taker1 stays reachable,
        // but size the perp leg so the insured close volume can exceed residual bad debt.
        OpenTakerParams memory t2 = taker1Params;
        t2.holder = TAKER_2_HOLDER;
        t2.margin = MIN_OPENING_MARGIN;
        t2.perpDelta = 0.35e6;
        t2.maxTotalFee = boundUSwapFee(t2.perpDelta);
        deal(USDC, TAKER_2_OPENER, MIN_OPENING_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), MIN_OPENING_MARGIN);
        taker2PosId = perp.openTaker(t2);
        vm.stopPrank();
    }

    function test_shadowOrder_oldDebitFirstUnderflows() public {
        vm.expectRevert(stdError.arithmeticError);
        underflowProbe.sub(0, 150);
    }

    function test_shadowOrder_creditInsuranceBeforeFeeDebit() public pure {
        uint256 margin = 0;
        uint256 debt = 150;
        uint256 insurance = 0;

        uint256 creatorAmt = 100;
        uint256 insuranceAmt = 200;
        debt -= creatorAmt;
        uint256 repaid = insuranceAmt < debt ? insuranceAmt : debt;
        debt -= repaid;
        uint256 liveInsurance = insuranceAmt - repaid;
        insurance += liveInsurance;

        uint256 deficit = 1_000e6;
        uint256 consumed = deficit < insurance ? deficit : insurance;
        insurance -= consumed;
        margin += consumed;
        debt += deficit - consumed;

        margin -= liveInsurance;

        assertEq(margin, 0);
        assertEq(insurance, 0);
        assertEq(debt, 999_999_850);
        assertEq(liveInsurance, 150);
    }

    /// @dev Market regression: totalMargin == 0 with bad debt smaller than the closing insurance fee;
    /// insolvent taker liquidates; buckets match credit-then-debit shadow.
    function test_zeroMarginSmallDebt_liquidateTaker_bucketsMatchShadowOrder() public {
        _crashUntilBothLiquidatable();

        FlatMarginRatios looseRatios = new FlatMarginRatios(1, 0, 0, 0.9e6, 0.5e6, 0.1e6);
        vm.prank(address(marketGovernor));
        perp.setMarginRatiosModule(looseRatios);

        uint256 volume1 = _closingVolume(takerPosId);
        uint256 margin = perp.solvencyState().totalMargin;
        uint128 makerMargin = position(perp, makerPosId).margin;
        (uint24 creatorFee, uint256 withdrawAmt) = _feeMatchingMargin(volume1, margin, makerMargin);

        if (withdrawAmt != 0) {
            vm.prank(MAKER_1_HOLDER);
            perp.adjustMaker(
                AdjustMakerParams({
                    posId: makerPosId,
                    marginDelta: -withdrawAmt.toInt128(),
                    liquidityDelta: 0,
                    amt0Limit: 0,
                    amt1Limit: 0,
                    deadline: EXPIRE_AFTER
                })
            );
        }

        FlatFees firstFees = new FlatFees(creatorFee, 0, 0, 0, 0, 0);
        vm.prank(address(marketGovernor));
        perp.setFeesModule(firstFees);
        assertEq(
            volume1.fullMulDivUp(creatorFee, E6),
            perp.solvencyState().totalMargin,
            "closing creator fee equals total margin"
        );

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, _fullTakerAmount(takerPosId));
        assertEq(perp.solvencyState().totalMargin, 0, "first close left margin at zero");
        uint256 debtBefore = perp.solvencyState().badDebt;
        assertGt(debtBefore, 0, "first close booked bad debt");
        assertTrue(perp.previewPosition(taker2PosId).liquidatable, "taker2 liquidatable");

        FlatFees zeroFees = new FlatFees(0, 0, 0, 0, 0, 0);
        vm.prank(address(marketGovernor));
        perp.setFeesModule(zeroFees);

        // Size insurance so the closing insurance fee exceeds outstanding bad debt (harness ratio 10x
        // is not enough when debt is millions; pick a rate that clears debt and leaves a live remainder).
        uint256 volume2 = _closingVolume(taker2PosId);
        uint24 creator2 = 1;
        uint256 creatorFeeAmt = volume2.fullMulDivUp(creator2, E6);
        require(creatorFeeAmt < debtBefore, "creator fee must leave residual debt");
        uint256 debtAfterCreator = debtBefore - creatorFeeAmt;
        // insurance fee = debtAfterCreator + extra live remainder (validated false-positive shape).
        uint256 targetInsuranceFee = debtAfterCreator + 150;
        uint24 insurance2 = uint24(_feeRateForAtLeast(volume2, targetInsuranceFee));
        uint256 insuranceFeeAmt = volume2.fullMulDivUp(insurance2, E6);
        assertGt(insuranceFeeAmt, debtAfterCreator, "insurance fee exceeds residual bad debt");

        uint256 liveInsurance = insuranceFeeAmt - debtAfterCreator;
        assertEq(perp.solvencyState().totalMargin, 0, "insured close starts at zero totalMargin");
        assertGt(liveInsurance, 0, "live insurance remainder is the deferred margin debit");

        FlatFees insuredFees = new FlatFees(creator2, insurance2, 0, 0, 0, 0);
        vm.prank(address(marketGovernor));
        perp.setFeesModule(insuredFees);

        uint256 marginBefore = 0;
        uint256 insuranceBefore = perp.feeFund().insurance;
        assertEq(perp.previewPosition(taker2PosId).pendingReserveUtil, 0);

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker2PosId, LIQUIDATION_FEE_RECIPIENT, _fullTakerAmount(taker2PosId));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(_badDebtBeforeFeesRemoved(logs), "accountBadDebt precedes removeSwapFees");
        (uint256 deficit, uint256 consumed) = _badDebtAccounted(logs);
        uint256 feeDebit = _swapFeesRemoved(logs);
        SwapResult memory sr = _swapResultFromTakerClosed(logs);

        assertEq(perp.positionOwner(taker2PosId), address(0), "taker2 fully closed");
        assertEq(feeDebit, liveInsurance, "only live insurance leaves totalMargin");
        assertEq(sr.feeFundFeeAmt, feeDebit, "SwapResult live fee-fund claim matches debit");

        uint256 shadowMargin = marginBefore + consumed - feeDebit;
        uint256 shadowInsurance = insuranceBefore + liveInsurance - consumed;
        uint256 shadowDebt = deficit - consumed; // pre-liq debt fully retired by fee socialization

        SolvencyState memory endState = perp.solvencyState();
        FeeFund memory fees = perp.feeFund();
        assertEq(endState.totalMargin, shadowMargin, "shadow margin matches market");
        assertEq(endState.badDebt, shadowDebt, "shadow bad debt matches market");
        assertEq(fees.insurance, shadowInsurance, "shadow insurance matches market");
        assertEq(endState.totalMargin, 0, "ending margin is zero after credit-then-debit");
        assertEq(fees.insurance, 0, "insurance drained covering the close");
    }

    function _feeRateForAtLeast(uint256 volume, uint256 minFee) internal pure returns (uint256 rate) {
        uint256 lo = 1;
        uint256 hi = E6;
        uint256 best = E6;
        while (lo <= hi) {
            uint256 mid = (lo + hi) / 2;
            if (volume.fullMulDivUp(mid, E6) >= minFee) {
                best = mid;
                hi = mid - 1;
            } else {
                lo = mid + 1;
            }
        }
        require(best <= type(uint24).max && volume.fullMulDivUp(best, E6) >= minFee, "no fee rate reaches target");
        return best;
    }

    function _badDebtBeforeFeesRemoved(Vm.Log[] memory logs) private pure returns (bool) {
        int256 badDebtIdx = -1;
        int256 feesIdx = -1;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.BadDebtAccounted.selector) badDebtIdx = int256(i);
            if (logs[i].topics[0] == IPerp.SwapFeesRemovedFromMargin.selector) feesIdx = int256(i);
        }
        return badDebtIdx >= 0 && feesIdx >= 0 && badDebtIdx < feesIdx;
    }

    function _crashUntilBothLiquidatable() internal {
        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();
        for (uint256 i; i < 10; ++i) {
            if (perp.previewPosition(takerPosId).liquidatable && perp.previewPosition(taker2PosId).liquidatable) {
                return;
            }
            skip(1 days);
            perp.touch();
        }
        assertTrue(perp.previewPosition(takerPosId).liquidatable, "taker1 liquidatable");
        assertTrue(perp.previewPosition(taker2PosId).liquidatable, "taker2 liquidatable");
    }

    function _closingVolume(uint256 posId) internal returns (uint256 volume) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, _fullTakerAmount(posId));
        SwapResult memory sr = _swapResultFromTakerClosed(vm.getRecordedLogs());
        volume = sr.delta.amount1().abs();
        vm.revertToState(snapshot);
    }

    function _feeMatchingMargin(uint256 volume, uint256 margin, uint128 makerMargin)
        internal
        pure
        returns (uint24 creatorFee, uint256 withdrawAmt)
    {
        uint256 withdrawable = makerMargin > MIN_KEPT_MARGIN ? makerMargin - MIN_KEPT_MARGIN : 0;
        uint256 floorMargin = withdrawable >= margin ? 0 : margin - withdrawable;
        uint256 lo = 1;
        uint256 hi = E6;
        uint256 best;
        while (lo <= hi) {
            uint256 mid = (lo + hi) / 2;
            if (volume.fullMulDivUp(mid, E6) >= floorMargin) {
                best = mid;
                hi = mid - 1;
            } else {
                lo = mid + 1;
            }
        }
        uint256 fee = best == 0 ? 0 : volume.fullMulDivUp(best, E6);
        require(best != 0 && fee <= margin && fee != 0, "no creator fee lands on reachable total margin");
        return (uint24(best), margin - fee);
    }

    function _fullTakerAmount(uint256 posId) internal view returns (uint128) {
        return int256(position(perp, posId).delta.amount0()).abs().toUint128();
    }

    function _swapResultFromTakerClosed(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (,, sr,,) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256));
                return sr;
            }
        }
        revert("TakerClosed not found");
    }

    function _badDebtAccounted(Vm.Log[] memory logs) internal pure returns (uint256 deficit, uint256 consumed) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.BadDebtAccounted.selector) {
                (deficit, consumed,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint128));
                return (deficit, consumed);
            }
        }
        revert("BadDebtAccounted not found");
    }

    function _swapFeesRemoved(Vm.Log[] memory logs) internal pure returns (uint256 feeAmt) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.SwapFeesRemovedFromMargin.selector) {
                (feeAmt,) = abi.decode(logs[i].data, (uint256, uint128));
                return feeAmt;
            }
        }
        revert("SwapFeesRemovedFromMargin not found");
    }
}

/// @dev Handler-level check: createBadDebtScenario's liquidateTaker path must keep the shadow matched.
contract FlowShadowOrderHandlerTest is EchidnaTester, StdAssertions {
    function test_createBadDebtScenario_shadowMatches() public {
        createBadDebtScenario(0, 1);
        assertFalse(unexpectedRevert);
        assertFalse(flowMismatch, "FlowAccounting must agree after bad-debt liquidation");
        assertGt(perp.solvencyState().badDebt, 0);
    }
}
