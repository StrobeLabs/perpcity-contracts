// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { E6 } from "src/libraries/Constants.sol";
import { Capacity, OpenInterest, Rates } from "src/libraries/Structs.sol";
import { UtilizationProbeFees } from "./../mocks/Fees.sol";
import { UtilizationPerpBase } from "./UtilizationPerpBase.sol";

/// @dev Utilization is private to PerpLogic, so these tests observe it through the rates every action caches. Each
/// side's bucket must be floor(oi * 1e6 / capacity), clamped to 1e6, with zero capacity at 1e6.
abstract contract UtilizationPrecisionBase is UtilizationPerpBase {
    function setUp() public virtual override {
        super.setUp();
        createUtilizationPerp(new UtilizationProbeFees());
    }

    /// @dev Opens maker 1 at ten times its default size, so its range holds more perps than the takers open.
    function _maker() internal {
        openMaker(
            makerParams(
                users.maker1, 10 * MAKER_1_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 10 * MAKER_1_LIQUIDITY
            )
        );
    }

    /// @dev Opens `perpDelta` as taker 1 when long and as taker 2 when short.
    function _taker(int256 perpDelta) internal {
        if (perpDelta > 0) openTaker(takerParams(users.taker1, TAKER_1_MARGIN, perpDelta));
        else openTaker(takerParams(users.taker2, TAKER_2_MARGIN, perpDelta));
    }

    /// @dev The rule: floor to the 1e6 bucket, clamp at 1e6, and treat zero capacity as full utilization.
    function _expectedBucket(uint128 oi, uint128 capacity) internal pure returns (uint256) {
        return capacity == 0 ? E6 : FixedPointMathLib.min(FixedPointMathLib.fullMulDiv(oi, E6, capacity), E6);
    }

    /// @dev Asserts the cached buckets match the rule for the current open interest and capacity, and returns them.
    function _assertBuckets() internal view returns (uint256 longBucket, uint256 shortBucket) {
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        Rates memory rates = perp.rates();
        longBucket = rates.longUtilFeePerDay;
        shortBucket = rates.shortUtilFeePerDay;
        assertEq(longBucket, _expectedBucket(oi.long, cap.long), "long utilization bucket");
        assertEq(shortBucket, _expectedBucket(oi.short, cap.short), "short utilization bucket");
    }
}
