// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, Q96} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

/// @title Repro_TickFundingFlip
/// @notice Both-ways PoC for finding rd2-C-01: the zero-for-one tick replay in `PerpLogic.crossTicks`
///         skips the current boundary tick when a descending swap starts exactly on it, leaving that
///         tick's funding outside-growth stale and corrupting maker funding settlement.
///
///         This test asserts a funding-CONSERVATION invariant: funding is a pure transfer between all
///         perp-inventory holders, so the sum of every position's settled funding must be ~0 (a few wei
///         of rounding dust). The bug breaks that invariant for the maker whose range boundary sits on
///         the skipped tick.
///
///         PASSES with the fix present (sum ~= 0). FAILS on the buggy baseline (sum off by ~12.6k wei).
contract Repro_TickFundingFlip is Base {
    int24 internal constant BOUNDARY = 39120; // 30 * 1304, exact TICK_SPACING multiple
    int24 internal constant MAKER_B_LOWER = 38970;

    // Conservation tolerance. The fix leaves a residual of ~2 wei (per-position round-up dust across the
    // six positions); the buggy baseline leaves ~12668 wei. 100 wei cleanly separates the two.
    int256 internal constant CONSERVATION_TOL = 100;

    bytes32 internal constant MAKER_ADJUSTED_SIG =
        keccak256("MakerAdjusted(uint256,int256,uint256,uint256,uint256)");

    function _deployPerpAtBoundary(bytes32 salt) internal returns (Perp p, IBeacon beacon) {
        // Index at the mid-point of the boundary tick's price band -> the market opens with slot0.tick
        // sitting exactly on the boundary (robust to wei rounding).
        uint160 sqrtLo = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint160 sqrtHi = TickMath.getSqrtPriceAtTick(BOUNDARY + 1);
        uint160 midSqrt = uint160((uint256(sqrtLo) + uint256(sqrtHi)) / 2);
        uint256 index = FixedPointMathLib.fullMulDiv(midSqrt, midSqrt, Q96);

        beacon = deployAndRegisterBeacon(index);
        Modules memory m = Modules({
            beacon: beacon,
            fees: IFees(address(fees)),
            funding: IFunding(address(funding)),
            marginRatios: IMarginRatios(address(marginRatios)),
            priceImpact: IPriceImpact(address(priceImpact)),
            pricing: IPricing(address(pricing))
        });
        p = Perp(perpFactory.createPerp(FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, m, EMA_WINDOW, salt));
    }

    /// Settle a maker's accrued funding with a zero-delta adjust and return the emitted `funding`.
    function _settleMakerFunding(Perp p, uint256 posId, address holder) internal returns (int256 funding) {
        vm.recordLogs();
        AdjustMakerParams memory params =
            AdjustMakerParams({posId: posId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0});
        vm.prank(holder);
        p.adjustMaker(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 1 && logs[i].topics[0] == MAKER_ADJUSTED_SIG) {
                (uint256 id, int256 f,,,) = abi.decode(logs[i].data, (uint256, int256, uint256, uint256, uint256));
                if (id == posId) funding = f;
            }
        }
    }

    /// A taker's whole-life funding (constant delta, never adjusted). Build-independent: it reads only the
    /// global `fundingX96` cumulative, never the per-tick outside-growth that the bug corrupts.
    function _takerFunding(Perp p, uint256 posId, int256 Fn) internal view returns (int256) {
        Position memory tp = p.positions(posId);
        return tp.delta.amount0() * (Fn - tp.lastCumlFundingX96) / int256(Q96);
    }

    function _tick(Perp p) internal view returns (int24 t) {
        (t,,,) = p.poolState();
    }

    function _abs(int256 x) internal pure returns (int256) {
        return x >= 0 ? x : -x;
    }

    /// rd2-C-01: Zero-For-One Tick Replay Skips The Current Boundary
    function test_rd2_C_01_zero_for_one_skips_current_boundary() public {
        (Perp p,) = _deployPerpAtBoundary(keccak256("rd2-C-01-flip"));
        assertEq(_tick(p), BOUNDARY, "market must open exactly on the boundary tick");

        // Maker A: wide range straddling the boundary. Its boundaries are 36870/40950 (NOT the boundary
        // tick), and none of them are crossed in this scenario, so its funding is build-independent.
        uint256 makerA = openMaker(p, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        // --- Excursion UP: accrue funding while price is ABOVE the boundary. This stamps the funding
        // divSqrt-price cumulative at a HIGH sqrtPrice. The boundary tick is deliberately NOT initialized
        // yet, so the later return swap resting on it cannot trigger the baseline's *other* off-by-one
        // (the `tick < endingTick` resting-tick over-cross), which would otherwise mask the skip bug. ---
        uint256 takerU = openTaker(p, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, 0.3e6); // long -> price up
        assertGt(_tick(p), BOUNDARY, "excursion must push price above the boundary");

        skip(30 minutes);
        // Poke so the price EMA catches up and the funding rate becomes materially nonzero at the high price.
        uint256 takerP = openTaker(p, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, 0.01e6);

        skip(30 minutes); // funding now accrues at the HIGH price and is stamped into fundingDivSqrtPX96 there

        // --- Return DOWN so the tick rests exactly back on the boundary. ---
        uint256 takerR = openTaker(p, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, -0.31e6);
        assertEq(_tick(p), BOUNDARY, "price must rest exactly on the boundary before it is initialized");

        // --- Initialize the boundary tick NOW (price already on it). `initTick` stamps the boundary's
        // outside-growth cumulatives with the accumulated HIGH-price divSqrt history. ---
        uint256 makerB = openMaker(p, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, 1e8, MAKER_B_LOWER, BOUNDARY);
        assertEq(_tick(p), BOUNDARY, "initializing maker B must not move price off the boundary");

        // --- FINAL descending (zero-for-one) swap: starts exactly on the boundary and crosses it downward.
        // Fix: crosses (flips) the boundary tick. Baseline: starts at boundary-1 and skips it. ---
        uint256 takerF = openTaker(p, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, -0.05e6);
        int24 tPost = _tick(p);
        assertLt(tPost, BOUNDARY, "final swap must cross the boundary downward");
        assertGe(tPost, MAKER_B_LOWER, "final tick must land inside maker B's range");

        skip(30 minutes); // accrue funding below the boundary as well

        // --- Settle every perp-inventory holder at the SAME timestamp (one shared fundingX96 checkpoint). ---
        int256 fA = _settleMakerFunding(p, makerA, MAKER_HOLDER);
        int256 fB = _settleMakerFunding(p, makerB, MAKER_HOLDER);
        int256 Fn = p.cumulatives().fundingX96;
        int256 fU = _takerFunding(p, takerU, Fn);
        int256 fP = _takerFunding(p, takerP, Fn);
        int256 fR = _takerFunding(p, takerR, Fn);
        int256 fF = _takerFunding(p, takerF, Fn);

        int256 sum = fA + fB + fU + fP + fR + fF;

        console2.log("fundingA (wide straddle) :", fA);
        console2.log("fundingB (boundary edge) :", fB);
        console2.log("fundingTakers            :", fU + fP + fR + fF);
        console2.log("CONSERVATION SUM         :", sum);

        // Funding is a pure transfer between all perp holders: the total settled must net to ~0.
        // Fix: sum ~= 2 wei (rounding dust). Baseline: the stale boundary tick corrupts maker B's
        // funding by ~12666 wei, so the invariant is violated.
        assertLe(_abs(sum), CONSERVATION_TOL, "funding conservation violated: boundary tick outside-growth is stale");
    }
}
