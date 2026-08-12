// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, Q96} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {FlatFees} from "../../../test/utils/PerpTestModules.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";

/// @title Repro_FeeWaterfall  —  Mechanism K (swap-fee insolvency waterfall + fee-withdrawal seniority)
/// @notice Flip PoCs authored on the clean baseline `fd04efb` for the K findings. Each test asserts the
///         FIXED behaviour (K applied) and is verified BOTH ways: reverting the relevant K hunk in
///         PerpLogic/Perp reproduces the baseline (buggy) outcome and fails the assertion; restoring
///         inverts it.
///
/// Shared bad-debt lever (identical to Repro_Solvency): open a two-maker book, put a long taker on it,
/// drop the beacon index to open a funding basis that drains the long, then liquidate it — the insolvent
/// close books uninsured `badDebt`. Fees accrue while `badDebt == 0`, so the fee buckets are non-empty
/// when the bad debt lands.
contract Repro_FeeWaterfall is Base {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    IBeacon internal beacon;
    Perp internal perp;

    address internal victim = makeAddr("k_victim");
    address internal traderB = makeAddr("k_traderB");
    address internal liqRec = makeAddr("k_liqRec");
    address internal donor = makeAddr("k_donor");
    address internal feeSink = makeAddr("k_feeSink");

    function setUp() public override {
        super.setUp();
        (IBeacon b, Perp p,) = deployBeaconAndPerp();
        beacon = b;
        perp = p;
    }

    function _setIndex(uint256 idx) internal {
        vm.mockCall(address(beacon), abi.encodeWithSignature("index()"), abi.encode(idx));
    }

    function _openBook() internal {
        openMaker(perp, makeAddr("k_m1o"), makeAddr("k_m1h"), 100e6, 335000000, 38700, 39540);
        openMaker(perp, makeAddr("k_m2o"), makeAddr("k_m2h"), 100e6, 70000000, 36870, 40950);
    }

    function _drain(uint256 idx, uint256 t1, uint256 t2) internal {
        _setIndex(idx);
        perp.touch();
        skip(t1);
        perp.touch();
        skip(t2);
        perp.touch();
    }

    function _fullTaker(uint256 id) internal view returns (uint128) {
        return int256(position(perp, id).delta.amount0()).abs().toUint128();
    }

    /// @dev Build the standard insolvent-close state: fee buckets accrued while solvent, then bad debt.
    function _seedFeesThenBadDebt() internal returns (uint256 vPos) {
        _openBook();
        vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long
        openTaker(perp, traderB, traderB, 30e6, -0.4e6); // short, stays healthy; both opens accrue fees

        _drain(INITIAL_INDEX / 2, 1 hours, 1 days);

        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(vPos)); // insolvent close -> uninsured bad debt
    }

    /* ============================================================== rd1-M-07 (Medium) */

    /// rd1-M-07: Fee withdrawals bypass bad-debt socialization.
    /// Baseline `collectCreatorFees` / `collectProtocolFees` `safeTransfer` the whole bucket, so a fee
    /// recipient walks past the outstanding bad debt untouched — while every margin payout is haircut by
    /// `socializeLoss`. K makes the fee claim junior: the bucket first repays bad debt dollar-for-dollar,
    /// and only the residual is paid out.
    function test_rd1_M_07_creator_fee_withdrawal_repays_bad_debt() public {
        _seedFeesThenBadDebt();

        uint80 creatorBucket = perp.feeFund().creatorFees;
        uint128 badDebtBefore = perp.solvencyState().badDebt;
        assertGt(creatorBucket, 0, "expected creator fees accrued while solvent");
        assertGt(badDebtBefore, 0, "expected outstanding uninsured bad debt");

        uint256 recvBefore = usdc.balanceOf(feeSink);
        vm.prank(FEE_RECIPIENT); // deployBeaconAndPerp sets the perp owner to FEE_RECIPIENT
        perp.collectCreatorFees(feeSink);
        uint256 received = usdc.balanceOf(feeSink) - recvBefore;

        uint256 absorbed = creatorBucket <= badDebtBefore ? creatorBucket : badDebtBefore;

        // FIXED: the bucket repaid bad debt first; recipient gets only the residual.
        assertEq(received, creatorBucket - absorbed, "recipient receives only the post-repayment residual");
        assertEq(perp.solvencyState().badDebt, badDebtBefore - absorbed, "bad debt repaid by the fee bucket");
        assertEq(perp.feeFund().creatorFees, 0, "bucket cleared");
        // The whole (tiny) bucket is junior to the (large) debt here, so the recipient is paid nothing
        // and the debt shrinks by exactly the bucket.
        assertEq(received, 0, "junior fee fully absorbed by senior bad debt");
    }

    /// Same seniority applied to the protocol fee bucket.
    function test_rd1_M_07_protocol_fee_withdrawal_repays_bad_debt() public {
        _seedFeesThenBadDebt();

        uint80 protocolBucket = perp.feeFund().protocolFees;
        uint128 badDebtBefore = perp.solvencyState().badDebt;
        assertGt(protocolBucket, 0, "expected protocol fees accrued while solvent");
        assertGt(badDebtBefore, 0, "expected outstanding bad debt");

        uint256 recvBefore = usdc.balanceOf(feeSink);
        vm.prank(owner); // ProtocolFeeManager owner is the authorized protocol-fee collector in Base
        perp.collectProtocolFees(feeSink);
        uint256 received = usdc.balanceOf(feeSink) - recvBefore;

        uint256 absorbed = protocolBucket <= badDebtBefore ? protocolBucket : badDebtBefore;
        assertEq(received, protocolBucket - absorbed, "recipient receives only the residual");
        assertEq(perp.solvencyState().badDebt, badDebtBefore - absorbed, "bad debt repaid by the fee bucket");
    }

    /* ============================================================== rd3-M-20 (Medium) */

    /// rd3-M-20: Opening collateral is omitted from same-transaction fee socialization.
    /// While bad debt is outstanding, a swap socializes its protocol/creator fees against
    /// `badDebt / totalMargin`. In `openTaker` the baseline runs that socialization BEFORE crediting the
    /// opening collateral, so the denominator is the stale, pre-deposit pool and the fee is over-haircut.
    /// K credits the opening collateral first, so the denominator is `totalMargin + margin`.
    ///
    /// Isolated with a zero-insurance fee module so the K3 insurance-first reorder cannot also touch the
    /// bad debt — the ONLY difference between baseline and K here is the socialization denominator.
    function test_rd3_M_20_opening_collateral_in_socialization_denominator() public {
        // creator = 1% (legible), insurance = 0 (isolate K2), lp = 1%, liqFee = 1%.
        IFees f = new FlatFees(0.01e6, 0, 0.01e6, 0.01e18, 0.01e18, 0.01e6);
        (IBeacon b, Perp p,) = deployBeaconAndPerp(
            IPricing(address(pricing)),
            IFunding(address(funding)),
            f,
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(priceImpact))
        );

        // Book + a long taker, then a deep drain and an insolvent liquidation -> uninsured bad debt.
        openMaker(p, makeAddr("k20_m1o"), makeAddr("k20_m1h"), 100e6, 335000000, 38700, 39540);
        openMaker(p, makeAddr("k20_m2o"), makeAddr("k20_m2h"), 100e6, 70000000, 36870, 40950);
        uint256 vPos = openTaker(p, victim, victim, 10e6, 0.4e6);
        vm.mockCall(address(b), abi.encodeWithSignature("index()"), abi.encode(INITIAL_INDEX / 2));
        p.touch();
        skip(1 hours);
        p.touch();
        skip(1 days);
        p.touch();
        vm.prank(liqRec);
        p.liquidateTaker(vPos, liqRec, int256(position(p, vPos).delta.amount0()).abs().toUint128());

        uint256 BD = uint256(p.solvencyState().badDebt);
        uint256 TMpre = uint256(p.solvencyState().totalMargin);
        assertGt(BD, 0, "expected uninsured bad debt");

        // Open the observing taker (a short is favourable after the index drop). Its swap socializes the
        // protocol + creator fees against the denominator under test.
        uint128 M = 40e6;
        (uint80 creatorBefore, uint80 protocolBefore) = _feeBuckets(p);
        uint256 tPos = openTaker(p, traderB, traderB, M, -0.3e6);
        (uint80 creatorAfter, uint80 protocolAfter) = _feeBuckets(p);

        uint256 booked = uint256(creatorAfter - creatorBefore) + uint256(protocolAfter - protocolBefore);

        // Reconstruct nonInsuranceFee for this swap from the executed quote volume.
        uint256 volume = int256(position(p, tPos).delta.amount1()).abs();
        uint256 nonIns = volume.fullMulDivUp(PROTOCOL_FEE, 1e6) + volume.fullMulDivUp(0.01e6, 1e6);

        // FIXED: haircut uses denominator (totalMargin + opening margin).
        uint256 haircutFixed = nonIns.fullMulDivUp(BD, TMpre + M);
        // Baseline would use the pre-deposit denominator (totalMargin only) -> a strictly larger haircut.
        uint256 haircutBaseline = nonIns.fullMulDivUp(BD, TMpre);

        assertEq(booked, nonIns - haircutFixed, "fee booked uses (totalMargin + margin) denominator");
        assertGt(haircutBaseline, haircutFixed, "baseline over-haircuts (stale, pre-deposit denominator)");
    }

    function _feeBuckets(Perp p) internal view returns (uint80 creator, uint80 protocol) {
        FeeFund memory ff = p.feeFund();
        return (ff.creatorFees, ff.protocolFees);
    }

    /* ============================================================== rd3-L-11 (Low) */

    /// rd3-L-11: Swap-fee ordering diverts protocol/creator fees into insurance.
    /// Baseline socializes the protocol/creator share against outstanding bad debt FIRST, then credits
    /// the insurance fee — so those junior claims are haircut to cover debt that the insurance reserve
    /// (the dedicated loss absorber) should have taken. K reorders: the insurance fee repays bad debt
    /// first, and only debt insurance cannot cover reaches the protocol/creator socialization.
    ///
    /// Economic magnitude is sub-atom at realistic debt/pool ratios (this is a Low). The flip is made
    /// exact by donating the bad debt down to a small residual that the observing swap's insurance fee
    /// fully covers: under K the residual is cleared by insurance FIRST, so protocol/creator are booked
    /// un-haircut (`booked == nonInsuranceFee`); baseline haircuts them (`booked < nonInsuranceFee`).
    function test_rd3_L_11_insurance_repays_bad_debt_before_creator_protocol() public {
        _openBook();
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long
        openTaker(perp, traderB, traderB, 30e6, -0.4e6); // short

        _drain(INITIAL_INDEX * 53 / 100, 1 hours, 1 days); // mild insolvency
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(vPos));

        uint256 R = uint256(perp.solvencyState().badDebt);
        assertGt(R, 0, "expected bad debt");

        // Donate the debt down to a small residual (insurance stays 0: donate repays debt first).
        uint128 residual = 2000;
        uint128 pay = uint128(R - residual);
        deal(USDC, donor, pay);
        vm.startPrank(donor);
        SafeTransferLib.safeApprove(USDC, address(perp), pay);
        perp.donate(pay);
        vm.stopPrank();
        assertEq(perp.solvencyState().badDebt, residual, "debt donated down to residual");
        assertEq(perp.feeFund().insurance, 0, "insurance still empty");

        // Observing swap: a fresh taker whose insurance fee (0.1% of volume) exceeds the residual.
        (uint80 cB, uint80 pB) = _feeBuckets(perp);
        uint256 tPos = openTaker(perp, makeAddr("k_obs"), makeAddr("k_obs"), 40e6, 0.3e6);
        (uint80 cA, uint80 pA) = _feeBuckets(perp);

        uint256 booked = uint256(cA - cB) + uint256(pA - pB);
        uint256 volume = int256(position(perp, tPos).delta.amount1()).abs();
        uint256 insFee = volume.fullMulDivUp(0.001e6, 1e6); // default insurance rate
        assertGt(insFee, residual, "insurance fee must cover the residual to clear it first");

        uint256 nonIns = volume.fullMulDivUp(PROTOCOL_FEE, 1e6) + volume.fullMulDivUp(0.0001e6, 1e6);

        // FIXED: insurance cleared the residual first, so protocol/creator are booked un-haircut.
        assertEq(perp.solvencyState().badDebt, 0, "insurance repaid the residual first");
        assertEq(booked, nonIns, "protocol/creator booked in full (no haircut)");
    }
}
