// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Funding as ProductionFunding} from "src/modules/Funding.sol";
import {Fees as ProductionFees} from "src/modules/Fees.sol";
import {MarginRatios as ProductionMarginRatios} from "src/modules/MarginRatios.sol";
import {PriceImpact as ProductionPriceImpact} from "src/modules/PriceImpact.sol";
import {Pricing as ProductionPricing} from "src/modules/Pricing.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    Cumulatives,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    SolvencyState
} from "src/libraries/Structs.sol";
import {Q96, USDC} from "src/libraries/Constants.sol";
import {FixedBeacon} from "../../mocks/Beacon.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";

/// @dev End-to-end regression for issue #330 using the deployment module parameters and the reported
/// fragmentation shape. The old per-position reconstruction made the final equity-coverage assertion fail.
contract FundingExtractionLifecycleTest is Base {
    using SafeTransferLib for address;

    uint256 internal constant FRAGMENTS = 100;
    uint128 internal constant FRAGMENT_MARGIN = 5e6;
    uint128 internal constant FRAGMENT_LIQUIDITY = 20_000;
    uint128 internal constant HONEST_MARGIN = 1_000e6;
    uint128 internal constant HONEST_LIQUIDITY = 10_000_000;
    uint128 internal constant TAKER_MARGIN = 100e6;
    int256 internal constant TAKER_PERP_DELTA = 50;
    uint256 internal constant INDEX = 100_000 * Q96;
    int24 internal constant TICK_LOWER = 113_340;
    int24 internal constant TICK_UPPER = 116_940;

    uint256 internal honestMakerId;
    uint256 internal takerId;
    uint256[] internal fragmentedMakerIds;

    function setUp() public override {
        super.setUp();

        Modules memory productionModules = Modules({
            beacon: new FixedBeacon(INDEX),
            fees: new ProductionFees(
                address(this),
                C_FEE,
                INS_FEE,
                ProductionFees.LpFeeConfig({
                    startFee: START_FEE,
                    targetFee: TARGET_FEE,
                    liquidityDecay: LIQUIDITY_DECAY,
                    volatilityScaler: VOLATILITY_SCALER,
                    maxFeeMultiplier: MAX_FEE_MULTIPLIER
                }),
                TARGET_UTILIZATION,
                SLOPE_BEFORE_TARGET,
                SLOPE_AFTER_TARGET,
                10_000
            ),
            funding: new ProductionFunding(address(this), 0.05e18, 1e18),
            marginRatios: new ProductionMarginRatios(
                address(this),
                2 days,
                ProductionMarginRatios.Ratios({init: 1e6, liq: 0.9e6, backstop: 0.8e6}),
                ProductionMarginRatios.Ratios({init: 0.1e6, liq: 0.05e6, backstop: 0.02e6})
            ),
            priceImpact: new ProductionPriceImpact(address(this), 0.1e18),
            pricing: new ProductionPricing(address(this), 0.1e18)
        });

        perp = createPerp(productionModules);

        honestMakerId = _openMaker(users.maker1, HONEST_MARGIN, HONEST_LIQUIDITY);

        for (uint256 i; i < FRAGMENTS; ++i) {
            fragmentedMakerIds.push(_openMaker(users.attacker, FRAGMENT_MARGIN, FRAGMENT_LIQUIDITY));
        }
        takerId = openTaker(
            OpenTakerParams({
                holder: users.attacker,
                margin: TAKER_MARGIN,
                perpDelta: TAKER_PERP_DELTA,
                amt1Limit: type(uint256).max,
                maxTotalFee: boundUSwapFeeAtIndex(TAKER_PERP_DELTA, INDEX),
                deadline: uint64(block.timestamp)
            })
        );
    }

    // Happy paths

    function test_fragmentedMakerCannotExtractHonestCollateralWithProductionModules() public {
        uint256 balanceBefore = USDC.balanceOf(users.attacker);
        for (uint256 day; day <= 365; ++day) {
            skip(1 days);
            perp.touch();
        }

        Cumulatives memory accrued = perp.cumulatives();
        assertNotEq(accrued.fundingX96, 0, "scenario did not accrue funding");
        _assertActiveEquityCovered();

        vm.startPrank(users.attacker);
        _closeTaker(takerId);
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            _closeMaker(fragmentedMakerIds[i]);
        }
        vm.stopPrank();

        uint256 attackerDeposit = FRAGMENT_MARGIN * FRAGMENTS + TAKER_MARGIN;
        assertLe(
            USDC.balanceOf(users.attacker),
            balanceBefore + attackerDeposit,
            "fragmentation extracted unposted collateral"
        );
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            assertEq(perp.positionOwner(fragmentedMakerIds[i]), address(0), "fragmented maker remained active");
        }
        assertEq(perp.positionOwner(takerId), address(0), "taker remained active");
        assertEq(perp.positionOwner(honestMakerId), users.maker1, "honest depth provider unexpectedly exited");
        _assertActiveEquityCovered();
    }

    // Helpers

    function _openMaker(address holder, uint128 margin, uint128 liquidity) internal returns (uint256) {
        OpenMakerParams memory params = makerParams(holder, margin, TICK_LOWER, TICK_UPPER, liquidity);
        params.deadline = uint64(block.timestamp);
        return openMaker(params);
    }

    function _closeTaker(uint256 posId) internal {
        int256 perpDelta = -int256(perp.positions(posId).delta.amount0());
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? type(uint256).max : 0,
                maxTotalFee: boundUSwapFeeAtIndex(perpDelta, INDEX),
                reduceOnly: true,
                deadline: uint64(block.timestamp)
            })
        );
    }

    function _closeMaker(uint256 posId) internal {
        uint128 liquidity = perp.makerDetails(posId).liquidity;
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -int128(liquidity),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: uint64(block.timestamp)
            })
        );
        if (perp.positionOwner(posId) != address(0)) _closeTaker(posId);
    }

    function _assertActiveEquityCovered() internal view {
        int256 totalEquity;
        if (perp.positionOwner(honestMakerId) != address(0)) {
            totalEquity += perp.previewPosition(honestMakerId).equity;
        }
        if (perp.positionOwner(takerId) != address(0)) totalEquity += perp.previewPosition(takerId).equity;
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            if (perp.positionOwner(fragmentedMakerIds[i]) != address(0)) {
                totalEquity += perp.previewPosition(fragmentedMakerIds[i]).equity;
            }
        }

        SolvencyState memory solvency = perp.solvencyState();
        int256 backing = int256(uint256(solvency.totalMargin) + uint256(solvency.badDebt));
        assertLe(totalEquity, backing + 1, "active equity exceeded recognised backing");
    }
}
