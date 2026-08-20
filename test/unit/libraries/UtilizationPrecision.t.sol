// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {Env, PerpStorage, PricePair, Rates} from "../../../src/libraries/Structs.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {Fees} from "../../../src/modules/Fees.sol";
import {E6, Q96} from "../../../src/libraries/Constants.sol";

contract EchoUtilizationFees is IFees {
    /// @inheritdoc IFees
    uint24 public constant cFee = 0;
    /// @inheritdoc IFees
    uint24 public constant insFee = 0;
    /// @inheritdoc IFees
    uint24 public constant liqFee = 0;

    /// @inheritdoc IFees
    /// @dev Unused: this double does not evaluate a utilization fee curve.
    uint256 public constant targetUtilization = 0;
    /// @inheritdoc IFees
    /// @dev Unused: see targetUtilization.
    uint256 public constant slopeBeforeTarget = 0;
    /// @inheritdoc IFees
    /// @dev Unused: see targetUtilization.
    uint256 public constant slopeAfterTarget = 0;

    /// @inheritdoc IFees
    /// @dev Solidity has no struct constants, so this stays a function. Unused: this double does not evaluate an
    ///      LP fee curve.
    function lpFeeConfig() external pure returns (uint24, uint24, uint128, uint24, uint24) {
        return (0, 0, 1, 0, E6);
    }

    /// @inheritdoc IFees
    function fees(uint128, PricePair memory, PricePair memory) external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    /// @inheritdoc IFees
    function utilFees(uint256 longUtilization, uint256 shortUtilization)
        external
        pure
        returns (uint64 longFee, uint64 shortFee)
    {
        return (uint64(longUtilization), uint64(shortUtilization));
    }
}

contract ZeroFunding is IFunding {
    /// @inheritdoc IFunding
    /// @dev Unused: this double returns a rate directly rather than capping a spread.
    uint256 public constant maxFundingPerDayPercent = 0;
    /// @inheritdoc IFunding
    /// @dev Unused: see maxFundingPerDayPercent.
    uint256 public constant fundingRateMultiplier = 0;

    /// @inheritdoc IFunding
    function funding(PricePair memory, PricePair memory, uint256) external pure returns (int88) {
        return 0;
    }
}

contract FixedPricing is IPricing {
    /// @inheritdoc IPricing
    /// @dev Unused: this double echoes the amm price and applies no bound.
    uint256 public constant maxPremiumRatio = 0;

    /// @inheritdoc IPricing
    function fairPrice(uint256 ammPrice, uint256, uint256, uint256) external pure returns (uint256) {
        return ammPrice;
    }
}

/// @dev Exposes rate refresh over directly seeded OI/capacity so utilization precision can be tested independently of
/// position and AMM setup.
contract UtilizationPrecisionHarness {
    PerpStorage internal s;
    IFunding internal immutable fundingModule;
    IPricing internal immutable pricingModule;

    constructor(IFunding fundingModule_, IPricing pricingModule_) {
        fundingModule = fundingModule_;
        pricingModule = pricingModule_;
    }

    function refresh(IFees feesModule, uint128 longOi, uint128 longCap, uint128 shortOi, uint128 shortCap)
        external
        returns (Rates memory)
    {
        s.oi.long = longOi;
        s.oi.short = shortOi;
        s.cap.long = longCap;
        s.cap.short = shortCap;

        Env memory env;
        env.modules.fees = feesModule;
        env.modules.funding = fundingModule;
        env.modules.pricing = pricingModule;

        PricePair memory prices = PricePair(uint128(Q96), uint128(Q96));
        PerpLogic.refreshRatesAndEmas(s, env, prices, prices);
        return s.rates;
    }
}

contract UtilizationPrecisionTest is Test {
    uint256 internal constant TARGET_UTILIZATION = 0.8e18;
    uint256 internal constant SLOPE_BEFORE_TARGET = 0.0125e18;
    uint256 internal constant SLOPE_AFTER_TARGET = 0.45e18;

    EchoUtilizationFees internal echoFees;
    Fees internal curveFees;
    UtilizationPrecisionHarness internal harness;

    function setUp() public {
        echoFees = new EchoUtilizationFees();
        curveFees = new Fees(
            address(this),
            0,
            0,
            IFees.LpFeeConfig({
                startFee: 0, targetFee: 0, liquidityDecay: 1, volatilityScaler: 0, maxFeeMultiplier: E6
            }),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );
        harness = new UtilizationPrecisionHarness(new ZeroFunding(), new FixedPricing());
    }

    function test_refreshRatesAndEmas_ForwardsExactBucketAndFloorsNonExactRatio() public {
        Rates memory exact = harness.refresh(echoFees, 333_333, 1_000_000, 0, 1);
        Rates memory nonExact = harness.refresh(echoFees, 1, 3, 0, 1);

        assertEq(exact.longUtilFeePerDay, 333_333, "exact E6 bucket changed");
        assertEq(nonExact.longUtilFeePerDay, 333_333, "non-exact ratio was not floored");
    }

    function test_refreshRatesAndEmas_PositiveSubPpmUtilizationIsZero() public {
        Rates memory rates = harness.refresh(echoFees, 1, 1_000_001, 0, 1);
        assertEq(rates.longUtilFeePerDay, 0, "sub-ppm utilization must occupy the zero bucket");

        Rates memory curveRates = harness.refresh(curveFees, 1, 1_000_001, 0, 1);
        (uint64 zeroUtilizationFee,) = curveFees.utilFees(0, 0);
        assertEq(curveRates.longUtilFeePerDay, zeroUtilizationFee, "sub-ppm utilization did not use the zero rate");
    }

    function test_refreshRatesAndEmas_RatiosInSameBucketUseSameCurveRate() public {
        Rates memory exact = harness.refresh(curveFees, 333_333, 1_000_000, 0, 1);
        Rates memory nonExact = harness.refresh(curveFees, 1, 3, 0, 1);
        (uint64 expected,) = curveFees.utilFees(333_333, 0);

        assertEq(exact.longUtilFeePerDay, expected, "exact bucket fee mismatch");
        assertEq(nonExact.longUtilFeePerDay, expected, "same bucket produced a different fee");
    }

    function test_refreshRatesAndEmas_ZeroCapacitySentinelClampsToFullUtilization() public {
        Rates memory sentinel = harness.refresh(echoFees, 1, 0, 0, 1);
        assertEq(sentinel.longUtilFeePerDay, type(uint24).max, "zero-capacity sentinel changed");

        Rates memory rates = harness.refresh(curveFees, 1, 0, 0, 1);
        (uint64 fullUtilizationFee,) = curveFees.utilFees(E6, 0);
        assertEq(rates.longUtilFeePerDay, fullUtilizationFee, "sentinel did not clamp to full utilization");
    }
}
