// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "../../src/Perp.sol";
import {USDC, POOL_MANAGER, MIN_TICK, MAX_TICK, TICK_SPACING} from "../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {PerpHandler} from "./handlers/PerpHandler.sol";
import {ActorManager} from "./handlers/ActorManager.sol";
import {GhostState} from "./ghosts/GhostState.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {WithdrawalController} from "../../src/WithdrawalController.sol";
import {ClaimStatus, WithdrawalConfig} from "../../src/libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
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

        bytes4[] memory selectors = new bytes4[](17);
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
        selectors[16] = PerpHandler.reduceLiquidity.selector;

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

    /// @dev Close-liquidity bound: each side's open interest never exceeds the perp the pool can
    /// physically execute in that side's closing direction (mirror of the on-chain checkPhysicalCapacity).
    function invariant_physicalCapacity_geq_oi() public view {
        OpenInterest memory oi = perp.openInterest();
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        assertLe(oi.long, longClose, "long OI exceeds physical close capacity");
        assertLe(oi.short, shortClose, "short OI exceeds physical close capacity");
    }

    /// @dev Tolerance for the physical-ledger reconciliation, in whole perp atoms. The base term absorbs
    /// the flooring of the two compared values plus sub-atom split dust from maker adds/removals. The
    /// per-swap term bounds pool-favoring swap rounding: each swap's filled amount can differ from the
    /// geometric amount implied by the price move by up to ~1 atom per initialized tick crossed (the range
    /// menu initializes at most a handful of ticks), and the rotation tracks the filled amount while the
    /// reference re-derives the geometric one. Drift beyond this scale is a real accounting bug, not dust.
    uint256 internal constant PHYS_RECON_BASE_TOLERANCE = 2;
    uint256 internal constant PHYS_RECON_PER_SWAP_TOLERANCE = 16;

    /// @dev Reconciliation: the maintained physical close-capacity ledger must match a slow reference
    /// re-derivation over the actual maker-liquidity set at the current AMM price (every unit of pool
    /// liquidity is attributable to an active maker position, since all liquidity enters through
    /// openMaker/adjustMaker). Catches missed credits/debits, wrong crosswise classification, and
    /// unbounded rounding drift in either direction after arbitrary action sequences.
    function invariant_physicalLedgerMatchesLiveReference() public view {
        (, uint160 sqrtPrice,,) = perp.poolState();

        uint256 refLongCloseX64;
        uint256 refShortCloseX64;
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity == 0) continue;
            uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
            uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);
            // crosswise: perp room below the price backs long closes, perp held above backs short closes
            if (sqrtPrice <= sqrtPl) {
                refShortCloseX64 += _amount0X64(sqrtPl, sqrtPu, maker.liquidity);
            } else if (sqrtPrice < sqrtPu) {
                refShortCloseX64 += _amount0X64(sqrtPrice, sqrtPu, maker.liquidity);
                refLongCloseX64 += _amount0X64(sqrtPl, sqrtPrice, maker.liquidity);
            } else {
                refLongCloseX64 += _amount0X64(sqrtPl, sqrtPu, maker.liquidity);
            }
        }

        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        uint256 tolerance = PHYS_RECON_BASE_TOLERANCE + PHYS_RECON_PER_SWAP_TOLERANCE * ghosts.swapCount();
        _assertReconciles(longClose, refLongCloseX64 >> 64, tolerance, "longClose");
        _assertReconciles(shortClose, refShortCloseX64 >> 64, tolerance, "shortClose");
    }

    function _assertReconciles(uint256 ledger, uint256 derived, uint256 tolerance, string memory side) internal pure {
        if (ledger > derived) {
            assertLe(ledger - derived, tolerance, string.concat(side, ": ledger over-reports close depth"));
        } else {
            assertLe(derived - ledger, tolerance, string.concat(side, ": ledger under-reports close depth"));
        }
    }

    /// @dev Mirror of PerpLogic.getAmount0X64 so the reference is derived independently of the ledger.
    function _amount0X64(uint160 sqrtPriceAX96, uint160 sqrtPriceBX96, uint128 liquidity)
        internal
        pure
        returns (uint256)
    {
        uint256 intermediate =
            FixedPointMathLib.fullMulDiv(uint256(liquidity) << 96, sqrtPriceBX96 - sqrtPriceAX96, sqrtPriceBX96);
        return FixedPointMathLib.fullMulDiv(intermediate, 1 << 64, sqrtPriceAX96);
    }

    /// @dev Second reconciliation, derived from the pool's own tick state instead of the Perp's maker
    /// records: walk every initialized tick through the tick bitmap, fold liquidityNet into the active
    /// liquidity of each tick interval, and price each interval's amount0 on its side of the current price.
    /// Independent of PerpStorage entirely, so a modifyLiq/record mismatch cannot hide behind matching
    /// bookkeeping. Also pins the rounding direction: V4 rounds the post-swap sqrt price in the pool's favour
    /// on both buys and sells, which only ever leaves the ledger *under*-reporting long-close depth and
    /// *over*-reporting short-close depth, so beyond flooring dust the opposite sign is an accounting bug.
    function invariant_physicalLedgerMatchesPoolTraversal() public view {
        (, uint160 sqrtPrice,,) = perp.poolState();
        (uint256 refLongCloseX64, uint256 refShortCloseX64) = _traversePool(perp.POOL_ID(), sqrtPrice);
        uint256 refLong = refLongCloseX64 >> 64;
        uint256 refShort = refShortCloseX64 >> 64;

        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        uint256 tolerance = PHYS_RECON_BASE_TOLERANCE + PHYS_RECON_PER_SWAP_TOLERANCE * ghosts.swapCount();
        _assertReconciles(longClose, refLong, tolerance, "traversal longClose");
        _assertReconciles(shortClose, refShort, tolerance, "traversal shortClose");
        assertLe(longClose, refLong + PHYS_RECON_BASE_TOLERANCE, "ledger over-reports long-close depth");
        assertGe(uint256(shortClose) + PHYS_RECON_BASE_TOLERANCE, refShort, "ledger under-reports short-close depth");
    }

    function _traversePool(PoolId poolId, uint160 sqrtPrice)
        internal
        view
        returns (uint256 longCloseX64, uint256 shortCloseX64)
    {
        int16 minWord = int16((MIN_TICK / TICK_SPACING) >> 8);
        int16 maxWord = int16((MAX_TICK / TICK_SPACING) >> 8);
        int128 liquidity; // active liquidity between the previous initialized tick and the next one
        int24 prevTick;
        bool started;
        for (int16 word = minWord; word <= maxWord; word++) {
            uint256 bitmap = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, word);
            if (bitmap == 0) continue;
            for (uint256 bit = 0; bit < 256; bit++) {
                if (bitmap & (1 << bit) == 0) continue;
                int24 tick = (int24(word) * 256 + int24(int256(bit))) * TICK_SPACING;
                if (started && liquidity > 0) {
                    (uint256 l, uint256 s) = _intervalCloseX64(prevTick, tick, uint128(liquidity), sqrtPrice);
                    longCloseX64 += l;
                    shortCloseX64 += s;
                }
                (, int128 liquidityNet) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, tick);
                liquidity += liquidityNet;
                prevTick = tick;
                started = true;
            }
        }
        assertEq(liquidity, 0, "liquidityNet does not net to zero across initialized ticks");
    }

    /// @dev Crosswise split of one tick interval's amount0 at the current price (see the per-maker reference).
    function _intervalCloseX64(int24 tickA, int24 tickB, uint128 liquidity, uint160 sqrtPrice)
        internal
        pure
        returns (uint256 longCloseX64, uint256 shortCloseX64)
    {
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(tickA);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(tickB);
        if (sqrtPrice <= sqrtA) {
            shortCloseX64 = _amount0X64(sqrtA, sqrtB, liquidity);
        } else if (sqrtPrice < sqrtB) {
            shortCloseX64 = _amount0X64(sqrtPrice, sqrtB, liquidity);
            longCloseX64 = _amount0X64(sqrtA, sqrtPrice, liquidity);
        } else {
            longCloseX64 = _amount0X64(sqrtA, sqrtB, liquidity);
        }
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
