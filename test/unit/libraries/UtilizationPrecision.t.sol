// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {UtilizationPrecisionBase} from "../../utils/UtilizationPrecisionBase.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {Funding} from "src/modules/Funding.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

contract UtilizationPrecisionTest is UtilizationPrecisionBase {
    function test_utilization_ZeroCapacityUsesFullBucket() public {
        perp.touch();
        Capacity memory cap = perp.capacity();
        assertEq(cap.long, 0, "no makers, no long capacity");
        assertEq(cap.short, 0, "no makers, no short capacity");
        (uint256 longBucket, uint256 shortBucket) = _assertBuckets();
        assertEq(longBucket, E6, "zero capacity must use the full bucket");
        assertEq(shortBucket, E6, "zero capacity must use the full bucket");
    }

    function test_utilization_PositiveSubPpmUtilizationIsZero() public {
        _maker();
        _taker(1); // one perp atom
        assertEq(perp.openInterest().long, 1);
        assertGt(perp.capacity().long, E6, "capacity must exceed 1e6 atoms for a sub-ppm ratio");
        (uint256 longBucket,) = _assertBuckets();
        assertEq(longBucket, 0, "sub-ppm utilization must occupy the zero bucket");
    }

    function test_utilization_FloorsToE6Bucket() public {
        _maker();
        _taker(0.3e6);
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        assertGt(cap.long, oi.long, "below full utilization");
        assertTrue(uint256(oi.long) * E6 % cap.long != 0, "ratio must fall between two buckets");
        (uint256 longBucket,) = _assertBuckets();
        assertEq(longBucket, uint256(oi.long) * E6 / cap.long, "bucket must round down");
    }

    function test_utilization_ClampsToFullBucketAboveCapacity() public {
        _maker();
        _taker(1e6);
        // Re-center the band three quarters of the way up the long's price move, half a move wide: it still holds
        // the pool price but cuts off the first quarter of the depth the long bought, so 0 < capacity < OI.
        (,, uint256 ammPrice,) = perp.poolState();
        uint256 move = ammPrice - INITIAL_INDEX;
        uint256 index = INITIAL_INDEX + move * 3 / 4;
        updateBeacon(index);
        band.setPriceImpactBound(FixedPointMathLib.fullMulDiv(move / 2, WAD, index));
        perp.touch();
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        assertGt(cap.long, 0, "capacity must stay positive");
        assertGt(oi.long, cap.long, "open interest must exceed capacity");
        (uint256 longBucket,) = _assertBuckets();
        assertEq(longBucket, E6, "utilization above capacity must clamp to the full bucket");
    }
}
