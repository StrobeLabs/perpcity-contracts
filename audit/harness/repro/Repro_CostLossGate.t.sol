// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, Q96} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {FlatFees} from "../../../test/utils/PerpTestModules.sol";
import {console2} from "@forge-std/src/console2.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";

/// @title Repro_CostLossGate  —  Mechanism L (cost/loss-inclusive eligibility, health & settlement)
/// @notice Flip PoCs authored on the clean baseline `fd04efb` for the L findings. Each asserts the FIXED
///         behaviour (L applied) and is verified BOTH ways: reverting the relevant L hunk in PerpLogic
///         reproduces the baseline outcome and fails the assertion; restoring inverts it.
contract Repro_CostLossGate is Base {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    IBeacon internal beacon;
    Perp internal perp;

    address internal victim = makeAddr("l_victim");
    address internal traderB = makeAddr("l_traderB");
    address internal liqRec = makeAddr("l_liqRec");

    function setUp() public override {
        super.setUp();
        (IBeacon b, Perp p,) = deployBeaconAndPerp();
        beacon = b;
        perp = p;
    }

    /// @dev Deploy a second perp with a custom fees module (used to widen the eligibility window).
    function _deployPerpWithFees(IFees fees_) internal returns (IBeacon b, Perp p) {
        (b, p,) = deployBeaconAndPerp(
            IPricing(address(pricing)),
            IFunding(address(funding)),
            fees_,
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(priceImpact))
        );
    }

    function _setIndex(IBeacon b, uint256 idx) internal {
        vm.mockCall(address(b), abi.encodeWithSignature("index()"), abi.encode(idx));
    }

    function _openBook(Perp p) internal {
        openMaker(p, makeAddr("l_m1o"), makeAddr("l_m1h"), 100e6, 335000000, 38700, 39540);
        openMaker(p, makeAddr("l_m2o"), makeAddr("l_m2h"), 100e6, 70000000, 36870, 40950);
    }

    function _drain(IBeacon b, Perp p, uint256 idx, uint256 t1, uint256 t2) internal {
        _setIndex(b, idx);
        p.touch();
        skip(t1);
        p.touch();
        skip(t2);
        p.touch();
    }

    function _fullTaker(Perp p, uint256 id) internal view returns (uint128) {
        return int256(position(p, id).delta.amount0()).abs().toUint128();
    }

    /* ============================================================== rd2-M-03 (Medium) */

    /// rd2-M-03: Insolvent liquidations pay fees out of shared collateral.
    /// Baseline nets the full liquidation fee into `netMargin` (deepening the shortfall booked as bad
    /// debt) AND then pays that fee out via `transferMargin`. On a mildly-insolvent close the shared
    /// pool still funds a positive reward while bad debt is simultaneously booked. L caps the reward at
    /// the position's own equity: an insolvent close pays the liquidator 0 and books no fee-manufactured
    /// bad debt.
    function test_rd2_M_03_insolvent_liquidation_pays_no_shared_fee() public {
        _openBook(perp);
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long
        openTaker(perp, traderB, traderB, 30e6, -0.4e6); // short, keeps the pool funded

        // Mild insolvency: deep enough that the full close is underwater, shallow enough that badDebt
        // stays below totalMargin (so baseline's socializeLoss only PARTIALLY haircuts the reward and
        // the liquidator is still paid a positive amount from the shared pool).
        _drain(beacon, perp, INITIAL_INDEX * 53 / 100, 1 hours, 1 days);

        uint256 liqBalBefore = usdc.balanceOf(liqRec);
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(perp, vPos));

        uint256 liqReward = usdc.balanceOf(liqRec) - liqBalBefore;
        uint128 badDebt = perp.solvencyState().badDebt;

        console2.log("badDebt", badDebt);
        console2.log("liqReward", liqReward);

        // FIXED: the close booked bad debt (it was insolvent) yet the liquidator was paid nothing from
        // the shared pool.
        assertGt(badDebt, 0, "insolvent close should book bad debt");
        assertEq(liqReward, 0, "insolvent close must not fund the liquidator from shared collateral");
    }

    /* ==================================================== rd1-M-08 / rd3-M-16 (Medium) */

    /// rd1-M-08 (== rd3-M-16, == Info rd2-I-17): taker liquidation eligibility ignores the mandatory
    /// settlement costs the SAME call will charge — the liquidation fee AND the close-swap fees.
    /// Baseline gates on `isHealthy(settledMargin + pnl, ...)`, so a position sitting just above the 5%
    /// maintenance ratio on nominal equity is judged `NotLiquidatable`, even though the unavoidable close
    /// costs drop it below maintenance. L folds `mandatoryCloseCost` (liq fee + swap fees, priced at the
    /// pre-swap gating mark) into the gate, so the position is correctly eligible.
    ///
    /// A high liquidation fee (10%) widens the window `(liqMr, liqMr + costRate)` so it is easy to land in.
    function test_rd1_M_08_taker_eligibility_includes_mandatory_costs() public {
        IFees hi = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 0.1e6); // liqFee = 10%
        (IBeacon b, Perp p) = _deployPerpWithFees(hi);
        _openBook(p);
        uint256 vPos = openTaker(p, victim, victim, 10e6, 0.4e6); // long

        // Drain into the eligibility window: nominal equity is still above maintenance (baseline says
        // NotLiquidatable) but equity net of the mandatory close costs is below it.
        _drain(b, p, INITIAL_INDEX * 60 / 100, 1 hours, 1 days);

        uint128 amt = _fullTaker(p, vPos);
        // FIXED: the position is eligible once mandatory costs are folded in — liquidation proceeds.
        vm.prank(liqRec);
        p.liquidateTaker(vPos, liqRec, amt);

        // Position was closed (full liquidation) — no taker delta remains.
        assertEq(position(p, vPos).delta.amount0(), int128(0), "position should be liquidated");
    }

    /* ============================================================== rd2-M-02 (Medium) */

    /// rd2-M-02: Bad debt ignored in health checks.
    /// `isHealthy` values equity at its nominal amount, but every payout is haircut by `socializeLoss`
    /// while bad debt is outstanding. During bad debt a maker can therefore still ADD CAPACITY on
    /// collateral that could never be paid out in full. L folds the socialization haircut into the health
    /// valuation (`realizableEquity`); in a market whose bad debt exceeds its collateral pool the
    /// realizable equity is zero, so the impaired position can no longer pass the maintenance gate.
    function test_rd2_M_02_bad_debt_blocks_capacity_add_on_impaired_collateral() public {
        // A maker we control (opener == holder so we can adjust it later).
        address capMaker = makeAddr("l_capMaker");
        uint256 mId = openMaker(perp, capMaker, capMaker, 100e6, 335000000, 38700, 39540);
        openMaker(perp, makeAddr("l_m2o"), makeAddr("l_m2h"), 100e6, 70000000, 36870, 40950);
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long

        // Deep, sustained funding drain -> the insolvent close books bad debt EXCEEDING the collateral
        // pool (badDebt > totalMargin), so the pool is fully impaired.
        _drain(beacon, perp, INITIAL_INDEX / 4, 1 hours, 30 days);
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(perp, vPos));
        assertGt(perp.solvencyState().badDebt, perp.solvencyState().totalMargin, "market should be fully impaired");

        // The maker tries to add capacity (more liquidity) on the impaired pool, funding it with margin.
        deal(USDC, capMaker, 100e6);
        vm.startPrank(capMaker);
        SafeTransferLib.safeApprove(USDC, address(perp), 100e6);
        // FIXED: realizable equity is zero on the impaired pool -> the maintenance gate rejects the add.
        vm.expectRevert(MarginRatioTooLow.selector);
        perp.adjustMaker(
            AdjustMakerParams({posId: mId, marginDelta: 100e6, liquidityDelta: 100000000, amt0Limit: type(uint256).max, amt1Limit: type(uint256).max})
        );
        vm.stopPrank();
    }

    /* ==================================================== rd2-M-01 / rd1-M-18 (Medium) — NOT CLOSED */

    /// rd2-M-01 (== rd1-M-18): a winning trader can fully exit, paid unhaircut from the shared pool,
    /// BEFORE the offsetting, lazily-settled loss is realized as bad debt — the loss then falls entirely
    /// on whoever remains. This is a property of LAZY loss realization (`accountBadDebt` only books at
    /// the insolvent close), not of the valuation gate, so **neither K nor L closes it**: with K+L applied
    /// the early exit is STILL unhaircut. Recorded here (passing on the fixed tree) with that attribution.
    /// L closes the *complementary* half — once the loss IS bad debt, exits and health are haircut
    /// consistently (see rd2-M-02) — but the pre-realization race needs eager settlement, out of scope.
    function test_rd2_M_01_winner_exits_unhaircut_before_loss_settles_NOT_CLOSED() public {
        _openBook(perp);
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long, will become the realized loss
        uint256 bPos = openTaker(perp, traderB, traderB, 30e6, -0.4e6); // short, profits as index falls

        _drain(beacon, perp, INITIAL_INDEX / 2, 1 hours, 1 days); // victim now deeply insolvent, not yet liquidated

        assertEq(perp.solvencyState().badDebt, 0, "loss is still latent: no bad debt booked yet");

        // The profitable short withdraws margin ahead of the insolvent close. badDebt == 0, so
        // socializeLoss is a no-op and the payout is UNHAIRCUT.
        uint256 recvBefore = usdc.balanceOf(traderB);
        vm.prank(traderB);
        perp.adjustTaker(AdjustTakerParams({posId: bPos, marginDelta: -10e6, perpDelta: 0, amt1Limit: 0}));
        uint256 received = usdc.balanceOf(traderB) - recvBefore;

        // Even with K + L applied, the early withdrawer takes the full amount, no haircut.
        assertEq(received, 10e6, "winner exits UNHAIRCUT before the loss settles (K/L do not close this)");

        // The loss only becomes bad debt now, borne by whoever stayed.
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(perp, vPos));
        assertGt(perp.solvencyState().badDebt, 0, "loss falls on the remaining pool after the winner has exited");
    }

}
