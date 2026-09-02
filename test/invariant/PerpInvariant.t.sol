// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpProperties} from "./properties/PerpProperties.sol";

contract PerpInvariantTest is Test, PerpProperties {
    function setUp() public {
        setup();

        bytes4[] memory selectors = new bytes4[](16);
        selectors[0] = this.openMaker.selector;
        selectors[1] = this.openTaker.selector;
        selectors[2] = this.donate.selector;
        selectors[3] = this.advanceTime.selector;
        selectors[4] = this.touch.selector;
        selectors[5] = this.moveIndex.selector;
        selectors[6] = this.adjustMargin.selector;
        selectors[7] = this.closePosition.selector;
        selectors[8] = this.liquidatePosition.selector;
        selectors[9] = this.backstopPosition.selector;
        selectors[10] = this.guardianPauseCycle.selector;
        selectors[11] = this.guardianReduceClaim.selector;
        selectors[12] = this.guardianTighten.selector;
        selectors[13] = this.guardianLowerTvlCap.selector;
        selectors[14] = this.adminRaiseTvlCap.selector;
        selectors[15] = this.releaseClaim.selector;
        targetContract(address(this));
        targetSelector(FuzzSelector({addr: address(this), selectors: selectors}));
    }

    /// @dev Runs after each fuzzed sequence. See https://www.getfoundry.sh/guides/invariant-testing#after-invariant-hook..
    function afterInvariant() public view {
        assertTrue(property_opensMatchNextPosId(), "opens diverged from minted posIds");
        assertTrue(property_closedSetBounded(), "closed set exceeds successful exit calls");
        assertTrue(property_releasesBounded(), "more releases than claims ever created");
        assertTrue(property_reducesBounded(), "recorded reductions exceed actual claim shrinkage");
        assertTrue(property_perpUsdcBoundedByIngress(), "perp USDC balance exceeds recorded ingress");
    }

    function invariant_solvency() public view {
        assertTrue(property_solvency(), "perp USDC short of accounting buckets beyond rounding tolerance");
    }

    function invariant_accountedTvlWithinCap() public view {
        assertTrue(property_accountedTvlWithinCap(), "accounted TVL exceeds the hard cap beyond rounding tolerance");
    }

    function invariant_capacity_geq_oi() public view {
        assertTrue(property_capacityGeqOi(), "open interest exceeds capacity");
    }

    function invariant_marginRatio_ordering() public view {
        assertTrue(property_marginRatioOrdering(), "margin ratio ordering violated");
    }

    function invariant_activePositionsHaveOwners() public view {
        assertTrue(property_activePositionsHaveOwners(), "active position owner diverged from intent");
    }

    function invariant_closedPositionsHaveNoOwner() public view {
        assertTrue(property_closedPositionsHaveNoOwner(), "closed position retains an owner");
    }

    function invariant_bucketAvailableLeqCapacity() public view {
        assertTrue(property_bucketAvailableLeqCapacity(), "bucket availability exceeds capacity");
    }

    function invariant_claimBookMatchesReserved() public view {
        assertTrue(property_claimBookMatchesReserved(), "claim book diverged from reserved liability");
    }

    function invariant_controllerCoversReserved() public view {
        assertTrue(property_controllerCoversReserved(), "controller USDC short of reserved claims");
    }

    function invariant_activePositionsHavePositiveMargin() public view {
        assertTrue(property_activePositionsHavePositiveMargin(), "active position has zero margin");
    }

    function invariant_tickRangeValid() public view {
        assertTrue(property_tickRangeValid(), "maker tick range invalid");
    }
}
