// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "../../src/Perp.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {PerpHandler} from "./handlers/PerpHandler.sol";
import {ActorManager} from "./handlers/ActorManager.sol";
import {GhostState} from "./ghosts/GhostState.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import "../../src/libraries/SharedStructs.sol";

contract PerpInvariantTest is Base {
    Perp internal perp;
    PerpHandler internal handler;
    ActorManager internal actorMgr;
    GhostState internal ghosts;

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
        handler = new PerpHandler(perp, ghosts, actorMgr);

        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = PerpHandler.openMaker.selector;
        selectors[1] = PerpHandler.openTaker.selector;
        selectors[2] = PerpHandler.donate.selector;
        selectors[3] = PerpHandler.advanceTime.selector;
        selectors[4] = PerpHandler.touch.selector;

        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    uint256 internal constant SOLVENCY_ROUNDING_TOLERANCE = 1024;

    /// @dev Solvency: Perp's USDC balance must cover all margin held by active positions
    /// plus the fee fund (insurance + creator + protocol fees). A small absolute tolerance
    /// is permitted because fee credits use round-up while protocol fees use round-down,
    /// which can leave tracked obligations a few wei above the literal USDC balance for
    /// micro-volume swaps. Any drift beyond this tolerance is treated as a real bug.
    function invariant_solvency() public view {
        uint256 perpUsdc = SafeTransferLib.balanceOf(USDC, address(perp));
        (uint80 insurance, uint80 creatorFees, uint80 protocolFees) = perp.feeFund();

        uint256[] memory active = ghosts.activePositions();
        uint256 sumMargin = 0;
        for (uint256 i = 0; i < active.length; i++) {
            (, uint128 margin,,,) = perp.positions(active[i]);
            sumMargin += uint256(margin);
        }

        uint256 obligations = sumMargin + uint256(insurance) + uint256(creatorFees) + uint256(protocolFees);
        if (obligations <= perpUsdc) return;

        uint256 shortfall = obligations - perpUsdc;
        assertLe(shortfall, SOLVENCY_ROUNDING_TOLERANCE, "perp USDC short of obligations beyond rounding tolerance");
    }

    /// @dev Capacity bound: open interest never exceeds available capacity.
    function invariant_capacity_geq_oi() public view {
        (uint128 longOi, uint128 shortOi) = perp.openInterest();
        (uint128 longCap, uint128 shortCap) = perp.capacity();
        assertLe(longOi, longCap, "long OI exceeds capacity");
        assertLe(shortOi, shortCap, "short OI exceeds capacity");
    }

    /// @dev Margin ratio ordering: liqMr >= backstopMr for every active position.
    function invariant_marginRatio_ordering() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            (,, uint24 liqMr, uint24 backstopMr,) = perp.positions(active[i]);
            assertGe(liqMr, backstopMr, "liq margin ratio below backstop ratio");
        }
    }

    /// @dev Active positions must have a holder (NFT not burned).
    function invariant_activePositionsHaveOwners() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            address owner = perp.ownerOf(active[i]);
            assertTrue(owner != address(0), "active position lost its owner");
        }
    }

    /// @dev Active positions must carry positive margin.
    function invariant_activePositionsHavePositiveMargin() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            (, uint128 margin,,,) = perp.positions(active[i]);
            assertGt(margin, 0, "active position has zero margin");
        }
    }

    /// @dev Tick range validity for active positions that are makers.
    function invariant_tickRangeValid() public view {
        uint256[] memory active = ghosts.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            (int24 tickLower, int24 tickUpper, uint128 liquidity,,,,) = perp.makerDetails(active[i]);
            if (liquidity > 0) assertLt(tickLower, tickUpper, "maker tick range invalid");
        }
    }

    /// @dev Total margin tracked by Perp's solvency state matches sum of active position margins
    /// plus any margin paid out in past closes (which we don't track precisely, so this is a one-way check).
    function invariant_totalMarginCoversActive() public view {
        (, uint128 totalMargin) = perp.solvencyState();
        uint256[] memory active = ghosts.activePositions();
        uint256 sumMargin = 0;
        for (uint256 i = 0; i < active.length; i++) {
            (, uint128 margin,,,) = perp.positions(active[i]);
            sumMargin += uint256(margin);
        }
        assertGe(uint256(totalMargin), sumMargin, "totalMargin under-counts active margin");
    }
}
