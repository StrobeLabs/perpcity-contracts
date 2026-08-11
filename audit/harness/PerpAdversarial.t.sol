// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {console2} from "forge-std/console2.sol";
import {Base} from "../../test/Base.sol";
import {Perp} from "../../src/Perp.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {AdversarialHandler} from "./AdversarialHandler.sol";
import {ActorManager} from "../../test/invariant/handlers/ActorManager.sol";
import {GhostState} from "../../test/invariant/ghosts/GhostState.sol";
import "../../src/libraries/Structs.sol";

/// @title PerpAdversarial
/// @notice Opt-in adversarial invariant campaign that drives EVERY trading entry point.
///
/// Run with:  FOUNDRY_PROFILE=adversarial forge test --match-contract PerpAdversarial -vv
///
/// This harness is deliberately kept OUT of the default `test/` tree (foundry.toml points the
/// `adversarial` profile's test dir at `audit/harness`). At the pre-audit baseline the bugs
/// these invariants target are still present, so an *effective* harness is expected to FAIL —
/// each failure is a machine-reproduced finding. Keeping it opt-in means the green default
/// suite still means "no regressions", while this profile means "which known bugs can the
/// fuzzer now reach on its own".
///
/// Each invariant below names the finding cluster it targets (see audit/analysis/regions.json
/// for the region each cluster maps onto). The point is REPLICATION first: prove the fuzzer,
/// once it can call liquidate/backstop/adjust, rediscovers what the auditors found by hand.
contract PerpAdversarialTest is Base {
    Perp internal perp;
    AdversarialHandler internal handler;
    ActorManager internal actorMgr;
    GhostState internal ghosts;

    // Small absolute tolerance: fee credits round up while protocol fees round down, so tracked
    // obligations can sit a few wei above the literal USDC balance for micro-volume swaps.
    uint256 internal constant SOLVENCY_ROUNDING_TOLERANCE = 1024;

    // IFunding documents funding as bounded at 1e18 ("100%"). No call site enforces it; this is
    // the tier-2 seam the region analysis flagged (region: accrual). We assert the DOCUMENTED
    // bound so a breach reproduces the unclamped-funding gap rather than hiding it.
    int256 internal constant FUNDING_DOC_CAP = 1e18;

    function setUp() public override {
        super.setUp();
        (, perp,) = deployBeaconAndPerp();

        address[] memory initialActors = new address[](4);
        initialActors[0] = makeAddr("alice");
        initialActors[1] = makeAddr("bob");
        initialActors[2] = makeAddr("carol");
        initialActors[3] = makeAddr("dave");

        actorMgr = new ActorManager(initialActors);
        ghosts = new GhostState();
        handler = new AdversarialHandler(perp, ghosts, actorMgr);

        // All eight trading entry points + price-pusher + time/donate. Contrast the default
        // PerpHandler, which registers only openMaker/openTaker/donate/advanceTime/touch.
        bytes4[] memory selectors = new bytes4[](13);
        selectors[0] = AdversarialHandler.openMaker.selector;
        selectors[1] = AdversarialHandler.openTaker.selector;
        selectors[2] = AdversarialHandler.pushPrice.selector;
        selectors[3] = AdversarialHandler.adjustTaker.selector;
        selectors[4] = AdversarialHandler.adjustMaker.selector;
        selectors[5] = AdversarialHandler.liquidateTaker.selector;
        selectors[6] = AdversarialHandler.liquidateMaker.selector;
        selectors[7] = AdversarialHandler.backstopTaker.selector;
        selectors[8] = AdversarialHandler.backstopMaker.selector;
        selectors[9] = AdversarialHandler.donate.selector;
        selectors[10] = AdversarialHandler.advanceTime.selector;
        selectors[11] = AdversarialHandler.touch.selector;
        selectors[12] = AdversarialHandler.openTaker.selector; // weight opens up

        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /* ------------------------------------------------------------ invariants */

    /// @dev SOLVENCY. Perp's USDC must cover all active margin + the fee fund.
    /// Targets clusters: "shared-pool settlement and loss socialization",
    /// "liquidation eligibility ignores settlement costs" (region: solvency).
    function invariant_solvency() public view {
        uint256 perpUsdc = SafeTransferLib.balanceOf(USDC, address(perp));
        FeeFund memory ff = perp.feeFund();
        uint256[] memory active = ghosts.activePositions();
        uint256 sumMargin;
        for (uint256 i; i < active.length; i++) sumMargin += uint256(perp.positions(active[i]).margin);
        uint256 obligations = sumMargin + uint256(ff.insurance) + uint256(ff.creatorFees) + uint256(ff.protocolFees);
        if (obligations <= perpUsdc) return;
        assertLe(obligations - perpUsdc, SOLVENCY_ROUNDING_TOLERANCE, "perp USDC short of obligations");
    }

    /// @dev LEDGER CONSISTENCY (Mechanism C). The tracked accounting buckets — the active-collateral pool
    /// `totalMargin` plus the FeeFund reserves — must be covered by real USDC. Unlike `invariant_solvency`
    /// above (which sums per-position `margin` FIELDS and so is broken by unclamped funding inflating those
    /// fields), this reconciles the LEDGER against the balance. Mechanism C keeps every settlement leg
    /// consistent (insurance spend recapitalises `totalMargin`, donations recapitalise, socialization uses
    /// the truthful `totalMargin + badDebt` base, and no bucket subtraction wraps), so `totalMargin` never
    /// drifts above the USDC that backs it.
    function invariant_accountingBucketsCovered() public view {
        uint256 perpUsdc = SafeTransferLib.balanceOf(USDC, address(perp));
        SolvencyState memory sv = perp.solvencyState();
        FeeFund memory ff = perp.feeFund();
        uint256 accounted =
            uint256(sv.totalMargin) + uint256(ff.insurance) + uint256(ff.creatorFees) + uint256(ff.protocolFees);
        if (accounted <= perpUsdc) return;
        assertLe(accounted - perpUsdc, SOLVENCY_ROUNDING_TOLERANCE, "totalMargin ledger drifts above USDC held");
    }

    /// @dev CAPACITY. Open interest never exceeds capacity.
    /// Targets: "capacity decoupled from executable liquidity" (region: capacity).
    function invariant_capacity_geq_oi() public view {
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        assertLe(oi.long, cap.long, "long OI exceeds capacity");
        assertLe(oi.short, cap.short, "short OI exceeds capacity");
    }

    /// @dev MARGIN ORDERING. liqMr >= backstopMr for every active position.
    /// Targets: "margin-gate timing and stale risk tiers" (region: margin-gate/solvency).
    function invariant_marginRatio_ordering() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i; i < active.length; i++) {
            Position memory p = perp.positions(active[i]);
            assertGe(p.liqMarginRatio, p.backstopMarginRatio, "liq ratio below backstop ratio");
        }
    }

    /// @dev ACTIVE POSITIONS carry positive margin and a live owner.
    function invariant_activePositionsWellFormed() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i; i < active.length; i++) {
            assertTrue(perp.ownerOf(active[i]) != address(0), "active position lost owner");
            assertGt(perp.positions(active[i]).margin, 0, "active position has zero margin");
        }
    }

    /// @dev TOTAL MARGIN state covers the sum of active margins (one-way).
    function invariant_totalMarginCoversActive() public view {
        SolvencyState memory sv = perp.solvencyState();
        uint256[] memory active = ghosts.activePositions();
        uint256 sumMargin;
        for (uint256 i; i < active.length; i++) sumMargin += uint256(perp.positions(active[i]).margin);
        assertGe(uint256(sv.totalMargin), sumMargin, "totalMargin under-counts active margin");
    }

    /// @dev FUNDING within the interface-documented cap. IFunding says funding is bounded at
    /// 1e18 but no call site clamps it. A breach reproduces the unclamped-funding seam
    /// (region: accrual). Documented-expectation check, labelled as such.
    function invariant_fundingWithinDocumentedCap() public view {
        int256 fpd = int256(perp.rates().fundingPerDay);
        int256 mag = fpd < 0 ? -fpd : fpd;
        assertLe(mag, FUNDING_DOC_CAP, "fundingPerDay exceeds IFunding-documented 1e18 cap");
    }

    /* ------------------------------------------------ coverage instrumentation */

    /// @dev After each run, report which adversarial paths the fuzzer actually reached. This
    /// is the anti-vacuity guard: if liq*Fired stays 0, the invariants above passed only
    /// because the dangerous paths were never entered — exactly the blind spot in the default
    /// harness. Emitted, not asserted, so a single cold run does not fail the campaign.
    function afterInvariant() public view {
        console2.log("--- adversarial coverage (cumulative) ---");
        console2.log("liquidateTaker fired :", handler.liqTakerFired());
        console2.log("liquidateMaker fired :", handler.liqMakerFired());
        console2.log("backstopTaker  fired :", handler.backstopTakerFired());
        console2.log("backstopMaker  fired :", handler.backstopMakerFired());
        console2.log("adjust         fired :", handler.adjustFired());
        console2.log("closes         fired :", handler.closesFired());
        console2.log("liquidate ghost count:", ghosts.liquidateCallCount());
        console2.log("reverts caught       :", ghosts.revertCount());
    }
}
