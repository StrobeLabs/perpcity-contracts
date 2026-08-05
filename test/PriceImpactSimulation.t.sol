// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import "../src/libraries/Constants.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {console2} from "forge-std/console2.sol";

/// @title PriceImpactSimulation
/// @notice Compares price impact curves across 7 liquidity density functions (same total capital).
///         Outputs CSV files consumed by script/plot_price_impact.py.
contract PriceImpactSimulation is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    enum Distribution { Normal, Uniform, Concentrated, Bimodal, BetaBearish, GappedNormal, OneSided }

    uint256 constant TOTAL_CAPITAL = 500_000e6; // $500K total across all makers
    uint256 constant NUM_MAKERS = 50;
    int24 constant CENTER_STEP = 120; // 4 * TICK_SPACING between maker centers

    // --- Weight functions ---

    /// @dev Raw (unnormalized) weight for maker at signed centerTick position.
    function _rawWeight(Distribution distribution, int256 centerTick) internal pure returns (uint256) {
        uint256 d = centerTick < 0 ? uint256(-centerTick) : uint256(centerTick);
        if (d >= 3000) return 0;
        uint256 r = 3000 - d;

        // --- Symmetric distributions ---
        if (distribution == Distribution.Normal) {
            return r * r;
        } else if (distribution == Distribution.Uniform) {
            return 1e6;
        } else if (distribution == Distribution.Concentrated) {
            return (r * r).fullMulDiv(r * r, 9_000_000);
        } else if (distribution == Distribution.Bimodal) {
            return (d * d).fullMulDiv(r * r, 9_000_000);
        }

        // --- Asymmetric / discontinuous ---
        if (distribution == Distribution.BetaBearish) {
            // Beta(3,5): x^2 * (6000-x)^4, peaks at centerTick ≈ -1000 (~10% below mark)
            uint256 x = uint256(centerTick + 3000); // maps [-3000, 2880] to [0, 5880]
            uint256 rx = 6000 - x;
            return x * x * rx * rx * rx * rx;
        } else if (distribution == Distribution.GappedNormal) {
            // Normal envelope but with 3 zero-liquidity gaps (simulates LP withdrawals)
            // Gap 1: ticks [-1800, -1500)  — ~15-18% below mark
            // Gap 2: ticks [-600, -300)    — ~3-6% below mark
            // Gap 3: ticks [900, 1200)     — ~9-12% above mark
            if (centerTick >= -1800 && centerTick < -1500) return 0;
            if (centerTick >= -600 && centerTick < -300) return 0;
            if (centerTick >= 900 && centerTick < 1200) return 0;
            return r * r;
        } else {
            // OneSided: heavy below mark (1x), light above (0.2x) — 5:1 ratio
            if (centerTick > 0) return r * r / 5;
            return r * r;
        }
    }

    // --- Trade sizes ---

    function _tradeSizes() internal pure returns (uint256[] memory sizes) {
        sizes = new uint256[](25);
        sizes[0] = 10e6; // $10
        sizes[1] = 50e6;
        sizes[2] = 100e6;
        sizes[3] = 250e6;
        sizes[4] = 500e6;
        sizes[5] = 750e6;
        sizes[6] = 1_000e6;
        sizes[7] = 1_500e6;
        sizes[8] = 2_000e6;
        sizes[9] = 3_000e6;
        sizes[10] = 5_000e6;
        sizes[11] = 7_500e6;
        sizes[12] = 10_000e6;
        sizes[13] = 15_000e6;
        sizes[14] = 20_000e6;
        sizes[15] = 25_000e6;
        sizes[16] = 30_000e6;
        sizes[17] = 40_000e6;
        sizes[18] = 50_000e6;
        sizes[19] = 75_000e6;
        sizes[20] = 100_000e6;
        sizes[21] = 125_000e6;
        sizes[22] = 150_000e6;
        sizes[23] = 200_000e6;
        sizes[24] = 250_000e6; // $250K
    }

    // --- Setup with distribution ---

    function _setupWithDistribution(Distribution distribution)
        internal
        returns (PoolId perpId, string memory liquidityCsv)
    {
        // 1. Deploy beacon + perp at price = 1
        DeployBeaconInputs memory beaconInputs = DeployBeaconInputs({
            initialBeaconIndexX96: UINT_Q96,
            initialBeaconCardinalityCap: 100
        });
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);

        CreatePerpInputs memory perpInputs =
            CreatePerpInputs({caller: makeAddr("creator"), startingSqrtPriceX96: uint160(UINT_Q96)});
        perpId = createPerp(perpInputs, beacon);

        // 2. Pass 1: compute raw weights and total
        uint256[50] memory rawWeights;
        uint256 totalRawWeight;

        for (uint256 i = 0; i < NUM_MAKERS; i++) {
            int24 centerTick = (int24(int256(i)) - 25) * CENTER_STEP;

            rawWeights[i] = _rawWeight(distribution, int256(centerTick));
            totalRawWeight += rawWeights[i];
        }

        // 3. Pass 2: place makers with normalized weights
        liquidityCsv = "tick_lower,tick_upper,liquidity,target_value_usdc\n";

        for (uint256 i = 0; i < NUM_MAKERS; i++) {
            if (rawWeights[i] == 0) continue;

            int24 centerTick = (int24(int256(i)) - 25) * CENTER_STEP;
            int24 absDist = centerTick < 0 ? -centerTick : centerTick;
            int24 halfWidth = (3 + absDist / 600) * TICK_SPACING;
            int24 tickLower = centerTick - halfWidth;
            int24 tickUpper = centerTick + halfWidth;

            if (tickLower < MIN_TICK) tickLower = MIN_TICK;
            if (tickUpper > MAX_TICK) tickUpper = MAX_TICK;
            if (tickLower >= tickUpper) continue;

            uint256 targetValue = TOTAL_CAPITAL * rawWeights[i] / totalRawWeight;
            if (targetValue < MIN_OPENING_MARGIN) continue;

            (uint128 liquidity, uint256 liquidityVal) =
                estimateLiquidityFromValue(perpId, tickLower, tickUpper, targetValue);
            if (liquidity == 0 || liquidity > type(uint120).max) continue;

            uint128 margin = uint128(liquidityVal);
            if (margin < MIN_OPENING_MARGIN) continue;

            address maker = makeAddr(string.concat("maker", vm.toString(i)));

            IPerpManager.OpenMakerPositionParams memory params = IPerpManager.OpenMakerPositionParams({
                holder: maker,
                margin: margin,
                liquidity: uint120(liquidity),
                tickLower: tickLower,
                tickUpper: tickUpper,
                maxAmt0In: type(uint128).max,
                maxAmt1In: type(uint128).max
            });

            mintAndApprove(maker, margin);
            vm.prank(maker);
            try perpManager.openMakerPos(perpId, params) {
                liquidityCsv = string.concat(
                    liquidityCsv,
                    vm.toString(int256(tickLower)),
                    ",",
                    vm.toString(int256(tickUpper)),
                    ",",
                    vm.toString(uint256(liquidity)),
                    ",",
                    vm.toString(liquidityVal),
                    "\n"
                );
            } catch {}
        }
    }

    // --- Simulation runner ---

    function _runSimulation(Distribution distribution, string memory label) internal {
        (PoolId perpId, string memory liquidityCsv) = _setupWithDistribution(distribution);

        vm.writeFile(string.concat("out/liquidity_", label, ".csv"), liquidityCsv);

        (uint160 sqrtP,,,) = slot0(perpId);
        uint256 spotPriceX96 = uint256(sqrtP).fullMulDiv(sqrtP, UINT_Q96);

        console2.log(string.concat("[", label, "] sqrtPriceX96:"), sqrtP);
        console2.log(string.concat("[", label, "] priceX96:"), spotPriceX96);

        uint256[] memory sizes = _tradeSizes();
        string memory csv =
            "direction,trade_size_usdc,perps_delta,eff_price_x96,spot_price_x96,impact_bps\n";

        // Long sweep: zeroForOne=false, isExactIn=true
        for (uint256 i = 0; i < sizes.length; i++) {
            (bytes memory err, int256 perpDelta,) = perpManager.quoteSwap(perpId, false, true, sizes[i], 0);

            if (err.length > 0 || perpDelta == 0) {
                console2.log(string.concat("[", label, "] LONG FAILED:"), sizes[i] / 1e6);
                continue;
            }

            uint256 perpOut = perpDelta > 0 ? uint256(perpDelta) : uint256(-perpDelta);
            uint256 effPriceX96 = sizes[i].fullMulDiv(UINT_Q96, perpOut);

            uint256 impactBps;
            if (effPriceX96 >= spotPriceX96) {
                impactBps = (effPriceX96 - spotPriceX96).fullMulDiv(10_000, spotPriceX96);
            }

            csv = string.concat(
                csv,
                "long,",
                vm.toString(sizes[i]),
                ",",
                vm.toString(perpOut),
                ",",
                vm.toString(effPriceX96),
                ",",
                vm.toString(spotPriceX96),
                ",",
                vm.toString(impactBps),
                "\n"
            );
        }

        // Short sweep: zeroForOne=true, isExactIn=false
        for (uint256 i = 0; i < sizes.length; i++) {
            (bytes memory err, int256 perpDelta,) = perpManager.quoteSwap(perpId, true, false, sizes[i], 0);

            if (err.length > 0 || perpDelta == 0) {
                console2.log(string.concat("[", label, "] SHORT FAILED:"), sizes[i] / 1e6);
                continue;
            }

            uint256 perpIn = perpDelta > 0 ? uint256(perpDelta) : uint256(-perpDelta);
            uint256 effPriceX96 = sizes[i].fullMulDiv(UINT_Q96, perpIn);

            uint256 impactBps;
            if (spotPriceX96 >= effPriceX96) {
                impactBps = (spotPriceX96 - effPriceX96).fullMulDiv(10_000, spotPriceX96);
            }

            csv = string.concat(
                csv,
                "short,",
                vm.toString(sizes[i]),
                ",",
                vm.toString(perpIn),
                ",",
                vm.toString(effPriceX96),
                ",",
                vm.toString(spotPriceX96),
                ",",
                vm.toString(impactBps),
                "\n"
            );
        }

        vm.writeFile(string.concat("out/price_impact_", label, ".csv"), csv);
        console2.log(string.concat("[", label, "] Done. Wrote CSVs."));
    }

    // --- Test entry points (one per distribution) ---

    function testPriceImpact_Normal() public {
        _runSimulation(Distribution.Normal, "normal");
    }

    function testPriceImpact_Uniform() public {
        _runSimulation(Distribution.Uniform, "uniform");
    }

    function testPriceImpact_Concentrated() public {
        _runSimulation(Distribution.Concentrated, "concentrated");
    }

    function testPriceImpact_Bimodal() public {
        _runSimulation(Distribution.Bimodal, "bimodal");
    }

    function testPriceImpact_BetaBearish() public {
        _runSimulation(Distribution.BetaBearish, "beta_bearish");
    }

    function testPriceImpact_GappedNormal() public {
        _runSimulation(Distribution.GappedNormal, "gapped");
    }

    function testPriceImpact_OneSided() public {
        _runSimulation(Distribution.OneSided, "one_sided");
    }
}
