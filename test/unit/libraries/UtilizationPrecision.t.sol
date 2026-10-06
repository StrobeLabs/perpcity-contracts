// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {Funding} from "src/modules/Funding.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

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
abstract contract UtilizationPrecisionBase is Base {
    using SafeTransferLib for address;

    uint256 internal constant WIDE_BAND = 0.99e18;
    uint128 internal constant LIQUIDITY = 3_350_000_000;

    Perp internal perp;
    PriceImpact internal band;

    function setUp() public virtual override {
        super.setUp();
        band = new PriceImpact(address(this), WIDE_BAND);
        modules.priceImpact = band;
        modules.funding = new Funding(address(this), 0, WAD);
        modules.pricing = new Pricing(address(this), 0);
        modules.fees = new UtilizationProbeFees();
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        deal(USDC, address(this), 10_000_000e6);
        USDC.safeApprove(address(perp), type(uint256).max);
    }

    function _maker() internal {
        perp.openMaker(
            OpenMakerParams(
                address(this),
                1000e6,
                MAKER_1_TICK_LOWER,
                MAKER_1_TICK_UPPER,
                LIQUIDITY,
                type(uint256).max,
                type(uint256).max,
                EXPIRE_AFTER
            )
        );
    }

    function _taker(int256 perpDelta) internal {
        perp.openTaker(
            OpenTakerParams(
                address(this), 1000e6, perpDelta, perpDelta > 0 ? type(uint256).max : 0, type(uint256).max, EXPIRE_AFTER
            )
        );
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

contract UtilizationPrecisionFuzzTest is UtilizationPrecisionBase {
    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 1000
    function testFuzz_utilization_BucketsFollowTheRule(uint256 longSize, uint256 shortSize, uint256 bound_) public {
        _maker();
        _taker(int256(bound(longSize, 1, 0.5e6)));
        _taker(-int256(bound(shortSize, 1, 0.5e6)));
        _assertBuckets();
        band.setPriceImpactBound(bound(bound_, 0.0005e18, WIDE_BAND));
        perp.touch();
        _assertBuckets();
    }
}
