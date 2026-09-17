// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {Funding as ProductionFunding} from "../../../src/modules/Funding.sol";
import {Fees as ProductionFees} from "../../../src/modules/Fees.sol";
import {MarginRatios as ProductionMarginRatios} from "../../../src/modules/MarginRatios.sol";
import {PriceImpact as ProductionPriceImpact} from "../../../src/modules/PriceImpact.sol";
import {Pricing as ProductionPricing} from "../../../src/modules/Pricing.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    Cumulatives,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    PositionPreview,
    SolvencyState
} from "../../../src/libraries/Structs.sol";
import {Q96, USDC} from "../../../src/libraries/Constants.sol";
import {FixedBeacon} from "../../mocks/Beacon.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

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

    address internal immutable ATTACKER = makeAddr("fragmentation-attacker");
    address internal immutable HONEST_MAKER = makeAddr("honest-maker");

    Perp internal market;
    uint256 internal honestMakerId;
    uint256 internal takerId;
    uint256[] internal fragmentedMakerIds;

    function setUp() public override {
        super.setUp();

        Modules memory productionModules = Modules({
            beacon: new FixedBeacon(INDEX),
            fees: new ProductionFees(
                address(this),
                100,
                1_000,
                ProductionFees.LpFeeConfig({
                    startFee: 10_000,
                    targetFee: 100,
                    liquidityDecay: 15_000_000,
                    volatilityScaler: 200_000,
                    maxFeeMultiplier: 2_000_000
                }),
                0.8e18,
                0.0125e18,
                0.45e18,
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

        market = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                productionModules,
                EMA_WINDOW,
                LATENCY,
                bytes32("funding-extraction"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, HONEST_MAKER, HONEST_MARGIN);
        vm.startPrank(HONEST_MAKER);
        USDC.safeApprove(address(market), type(uint256).max);
        honestMakerId = _openMaker(HONEST_MAKER, HONEST_MARGIN, HONEST_LIQUIDITY);
        vm.stopPrank();

        deal(USDC, ATTACKER, FRAGMENT_MARGIN * FRAGMENTS + TAKER_MARGIN);
        vm.startPrank(ATTACKER);
        USDC.safeApprove(address(market), type(uint256).max);
        for (uint256 i; i < FRAGMENTS; ++i) {
            fragmentedMakerIds.push(_openMaker(ATTACKER, FRAGMENT_MARGIN, FRAGMENT_LIQUIDITY));
        }
        takerId = market.openTaker(
            OpenTakerParams({
                holder: ATTACKER,
                margin: TAKER_MARGIN,
                perpDelta: TAKER_PERP_DELTA,
                amt1Limit: type(uint256).max,
                maxTotalFee: boundUSwapFeeAtIndex(TAKER_PERP_DELTA, INDEX),
                deadline: uint64(block.timestamp)
            })
        );
        vm.stopPrank();
    }

    function test_fragmentedMakerCannotExtractHonestCollateralWithProductionModules() public {
        for (uint256 day; day <= 365; ++day) {
            skip(1 days);
            market.touch();
        }

        Cumulatives memory accrued = market.cumulatives();
        assertNotEq(accrued.fundingX96, 0, "scenario did not accrue funding");
        _assertPendingFundingConserved();
        _assertActiveEquityCovered();

        vm.startPrank(ATTACKER);
        _closeTaker(takerId);
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            _closeMaker(fragmentedMakerIds[i]);
        }
        vm.stopPrank();

        uint256 attackerDeposit = FRAGMENT_MARGIN * FRAGMENTS + TAKER_MARGIN;
        assertLe(USDC.balanceOf(ATTACKER), attackerDeposit, "fragmentation extracted unposted collateral");
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            assertEq(market.positionOwner(fragmentedMakerIds[i]), address(0), "fragmented maker remained active");
        }
        assertEq(market.positionOwner(takerId), address(0), "taker remained active");
        assertEq(market.positionOwner(honestMakerId), HONEST_MAKER, "honest depth provider unexpectedly exited");
        _assertActiveEquityCovered();
    }

    function _openMaker(address holder, uint128 margin, uint128 liquidity) internal returns (uint256) {
        return market.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: liquidity,
                maxAmt0In: type(uint256).max,
                maxAmt1In: type(uint256).max,
                deadline: uint64(block.timestamp)
            })
        );
    }

    function _closeTaker(uint256 posId) internal {
        int256 perpDelta = -int256(market.positions(posId).delta.amount0());
        market.adjustTaker(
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
        uint128 liquidity = market.makerDetails(posId).liquidity;
        market.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -int128(liquidity),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: uint64(block.timestamp)
            })
        );
        if (market.positionOwner(posId) != address(0)) _closeTaker(posId);
    }

    function _assertPendingFundingConserved() internal view {
        int256 netFunding;
        netFunding += market.previewPosition(honestMakerId).pendingFunding;
        netFunding += market.previewPosition(takerId).pendingFunding;
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            netFunding += market.previewPosition(fragmentedMakerIds[i]).pendingFunding;
        }
        assertGe(netFunding, -1, "funding minted an aggregate claim");
    }

    function _assertActiveEquityCovered() internal view {
        int256 totalEquity;
        if (market.positionOwner(honestMakerId) != address(0)) {
            totalEquity += market.previewPosition(honestMakerId).equity;
        }
        if (market.positionOwner(takerId) != address(0)) totalEquity += market.previewPosition(takerId).equity;
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            if (market.positionOwner(fragmentedMakerIds[i]) != address(0)) {
                totalEquity += market.previewPosition(fragmentedMakerIds[i]).equity;
            }
        }

        SolvencyState memory solvency = market.solvencyState();
        int256 backing = int256(uint256(solvency.totalMargin) + uint256(solvency.badDebt));
        assertLe(totalEquity, backing + 1, "active equity exceeded recognised backing");
    }
}
