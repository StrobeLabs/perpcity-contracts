// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "../../src/Perp.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {PerpHandler} from "./handlers/PerpHandler.sol";
import {ActorManager} from "./handlers/ActorManager.sol";
import {GhostState} from "./ghosts/GhostState.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {WithdrawalController} from "../../src/WithdrawalController.sol";
import {ClaimStatus, WithdrawalConfig} from "../../src/libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import "../../src/libraries/Structs.sol";

contract PerpInvariantTest is Base {
    Perp internal perp;
    PerpHandler internal handler;
    ActorManager internal actorMgr;
    GhostState internal ghosts;

    WithdrawalController internal controller;

    function setUp() public override {
        super.setUp();

        // Tightened so both payout paths (instant and escrowed) are exercised, with a finite TVL cap so
        // ingress admission is exercised; the cap handlers pinch and raise it live.
        (IBeacon beacon, Perp deployed,) =
            deployBeaconAndPerp(WithdrawalConfig({capacity: 20_000e6, refillPerSecond: 50e6, challengeWindow: 1 hours}));
        perp = deployed;
        controller = WithdrawalController(perp.withdrawalController());

        // Finite TVL cap so ingress admission is exercised; the cap handlers pinch and raise it live.
        vm.prank(FEE_RECIPIENT);
        perp.lowerTvlCap(500_000e6);

        // Donations are owner-restricted by default; enable the permissionless path so the
        // donate handler can keep contributing from arbitrary actors.
        vm.prank(FEE_RECIPIENT);
        perp.setPermissionlessDonationsEnabled(true);

        address[] memory initialActors = new address[](4);
        initialActors[0] = makeAddr("alice");
        initialActors[1] = makeAddr("bob");
        initialActors[2] = makeAddr("carol");
        initialActors[3] = makeAddr("dave");

        actorMgr = new ActorManager(initialActors);
        ghosts = new GhostState();
        handler = new PerpHandler(
            perp,
            ghosts,
            actorMgr,
            IdentityBeacon(address(beacon)),
            ecdsaVerifier,
            OWNER_PK,
            INITIAL_INDEX,
            controller,
            FEE_RECIPIENT,
            address(marketGovernor)
        );

        bytes4[] memory selectors = new bytes4[](16);
        selectors[0] = PerpHandler.openMaker.selector;
        selectors[1] = PerpHandler.openTaker.selector;
        selectors[2] = PerpHandler.donate.selector;
        selectors[3] = PerpHandler.advanceTime.selector;
        selectors[4] = PerpHandler.touch.selector;
        selectors[5] = PerpHandler.moveIndex.selector;
        selectors[6] = PerpHandler.adjustMargin.selector;
        selectors[7] = PerpHandler.closePosition.selector;
        selectors[8] = PerpHandler.liquidatePosition.selector;
        selectors[9] = PerpHandler.backstopPosition.selector;
        selectors[10] = PerpHandler.releaseClaim.selector;
        selectors[11] = PerpHandler.guardianPauseCycle.selector;
        selectors[12] = PerpHandler.guardianReduceClaim.selector;
        selectors[13] = PerpHandler.guardianTighten.selector;
        selectors[14] = PerpHandler.guardianLowerTvlCap.selector;
        selectors[15] = PerpHandler.adminRaiseTvlCap.selector;

        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    uint256 internal constant SOLVENCY_ROUNDING_TOLERANCE = 1024;

    /// @dev Solvency: the actual USDC balance must cover the explicit accounting buckets -- totalMargin (the
    /// active collateral pool) plus the fee fund (insurance + creator + protocol fees). A small absolute
    /// tolerance is permitted because fee credits use round-up while protocol fees use round-down, which can
    /// leave tracked obligations a few wei above the literal USDC balance for micro-volume swaps. Any drift
    /// beyond this tolerance is treated as a real bug.
    ///
    /// Note this deliberately compares against totalMargin rather than the sum of stored per-position margins:
    /// stored margins are lazy settlement snapshots, so once handlers settle positions one-sidedly (e.g. a
    /// maker converting after funding/utilization accrued against an unsettled taker) the same accrued flow is
    /// transiently reflected in one position's stored margin but not yet removed from the counterparty's,
    /// making stored-margin sums incomparable to totalMargin or to the USDC balance.
    function invariant_solvency() public view {
        uint256 perpUsdc = SafeTransferLib.balanceOf(USDC, address(perp));
        SolvencyState memory solvency = perp.solvencyState();
        FeeFund memory feeFund = perp.feeFund();

        uint256 accounted = uint256(solvency.totalMargin) + uint256(feeFund.insurance) + uint256(feeFund.creatorFees)
            + uint256(feeFund.protocolFees);
        if (accounted <= perpUsdc) return;

        uint256 shortfall = accounted - perpUsdc;
        assertLe(
            shortfall, SOLVENCY_ROUNDING_TOLERANCE, "perp USDC short of accounting buckets beyond rounding tolerance"
        );
    }

    /// @dev The TVL hard cap: accounted custody (perp buckets plus controller escrow) never exceeds the
    /// cap. Ingress reverts above it, everything else moves value between buckets or out of the market,
    /// and the suite's guardian handler never lowers the cap below current TVL -- so the bound holds
    /// globally. The solvency rounding tolerance absorbs micro-volume fee rounding dust.
    function invariant_accountedTvlWithinCap() public view {
        assertLe(
            perp.accountedTvl(),
            perp.tvlCap() + SOLVENCY_ROUNDING_TOLERANCE,
            "accounted TVL exceeds the hard cap beyond rounding tolerance"
        );
    }

    /// @dev Capacity bound: open interest never exceeds available capacity.
    function invariant_capacity_geq_oi() public view {
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        assertLe(oi.long, cap.long, "long OI exceeds capacity");
        assertLe(oi.short, cap.short, "short OI exceeds capacity");
    }

    /// @dev Margin ratio ordering: ratios are read live from the module on every gate, so the module's
    /// active tuples (the values every position is judged against) must stay ordered init >= liq >= backstop.
    function invariant_marginRatio_ordering() public view {
        (uint24 makerInit, uint24 makerLiq, uint24 makerBackstop) = marginRatios.makerMarginRatios();
        assertGe(makerInit, makerLiq, "maker init margin ratio below liq ratio");
        assertGe(makerLiq, makerBackstop, "maker liq margin ratio below backstop ratio");
        (uint24 takerInit, uint24 takerLiq, uint24 takerBackstop) = marginRatios.takerMarginRatios();
        assertGe(takerInit, takerLiq, "taker init margin ratio below liq ratio");
        assertGe(takerLiq, takerBackstop, "taker liq margin ratio below backstop ratio");
    }

    /// @dev Active positions must carry exactly the handler-intended owner: the requested holder at open,
    /// or the recipient after a successful backstop. Nothing else may move ownership.
    function invariant_activePositionsHaveOwners() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            address expected = ghosts.expectedOwner(active[i]);
            assertTrue(expected != address(0), "ghost lost its expected owner");
            assertEq(perp.positionOwner(active[i]), expected, "active position owner diverged from intent");
        }
    }

    /// @dev Fully exited positions (economically empty at exit time) must have no recorded owner, and their
    /// IDs must never be revived by later operations.
    function invariant_closedPositionsHaveNoOwner() public view {
        uint256[] memory closed = ghosts.closedPositions();
        for (uint256 i = 0; i < closed.length; i++) {
            assertEq(perp.positionOwner(closed[i]), address(0), "closed position retains an owner");
        }
    }

    /// @dev The instant bucket's availability never exceeds its capacity.
    function invariant_bucketAvailableLeqCapacity() public view {
        (uint128 capacity, uint128 available,,) = controller.rateLimit();
        assertLe(available, capacity, "bucket availability exceeds capacity");
    }

    /// @dev The claim book always reconciles: the sum of pending claims' current amounts equals the
    /// reserved-liability counter, through creations, reductions, cancellations, and releases.
    function invariant_claimBookMatchesReserved() public view {
        uint256 next = controller.nextClaimId();
        uint256 sumPending = 0;
        for (uint256 id = 1; id < next; id++) {
            (, uint128 currentAmount,,, ClaimStatus status,) = controller.claims(id);
            if (status == ClaimStatus.Pending) sumPending += currentAmount;
        }
        assertEq(sumPending, controller.totalReserved(), "claim book diverged from reserved liability");
    }

    /// @dev The controller's USDC balance always covers the total reserved for pending claims.
    function invariant_controllerCoversReserved() public view {
        assertGe(
            SafeTransferLib.balanceOf(USDC, address(controller)),
            controller.totalReserved(),
            "controller USDC short of reserved claims"
        );
    }

    /// @dev Active positions must carry positive margin.
    function invariant_activePositionsHavePositiveMargin() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            assertGt(perp.positions(active[i]).margin, 0, "active position has zero margin");
        }
    }

    /// @dev Tick range validity for active positions that are makers.
    function invariant_tickRangeValid() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity > 0) assertLt(maker.tickLower, maker.tickUpper, "maker tick range invalid");
        }
    }
}
