// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {UtilizationMarketBase} from "./UtilizationMarketBase.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";

import {PriceImpact} from "src/modules/PriceImpact.sol";

import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

/// @dev Returns the utilization buckets PerpLogic passes in as the cached rates, so tests can read them directly.
/// Swap and liquidation fees are zero.
contract UtilizationProbeFees is IFees {
    function fees(uint128, PricePair calldata, PricePair calldata) external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return 0;
    }

    function utilFees(uint256 longUtilization, uint256 shortUtilization) external pure returns (uint64, uint64) {
        return (uint64(longUtilization), uint64(shortUtilization));
    }
}

/// @dev Utilization is private to PerpLogic, so these tests observe it through the rates every action caches. Each
/// side's bucket must be floor(oi * 1e6 / capacity), clamped to 1e6, with zero capacity at 1e6.
abstract contract UtilizationPrecisionBase is UtilizationMarketBase {
    uint128 internal constant LIQUIDITY = 3_350_000_000;

    PriceImpact internal band;

    function setUp() public virtual override {
        super.setUp();
        band = new PriceImpact(address(this), WIDE_BAND);
        configureUtilization(new UtilizationProbeFees(), band);
    }

    function _maker() internal {
        perp.openMaker(makerParams(address(this), 1000e6, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, LIQUIDITY));
    }

    function _taker(int256 perpDelta) internal {
        perp.openTaker(takerParams(address(this), 1000e6, perpDelta, type(uint256).max));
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
