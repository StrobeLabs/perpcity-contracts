// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MIN_OPENING_MARGIN} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";

/// @dev Fees module that sets creator / insurance / LP fees to zero while leaving a
///      normal 1% liquidation fee. Represents the "low-fee configuration" from rd3-H-04:
///      only the default 0.01% protocol fee remains active on taker volume.
contract ZeroMarketFees is IFees {
    function fees() external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    function utilFees(uint256, uint256) external pure returns (uint64, uint64) {
        return (0, 0);
    }

    function liqFee() external pure returns (uint24) {
        return 0.01e6; // 1%
    }
}

/// @dev Price-impact module with effectively no bound. Part of the unsafe market
///      configuration surface described in rd3-H-04 ("...and the price-impact bound").
contract WidePriceImpact is IPriceImpact {
    function sqrtPriceBounds(uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (0, type(uint256).max);
    }
}

/// @dev Fees module whose creator + insurance + LP fees sum to more than 100% of volume, i.e. an
///      aggregate-swap-fee configuration that would charge a swap more than the volume it moves.
contract OverCapFees is IFees {
    function fees() external pure returns (uint24, uint24, uint24) {
        return (0.5e6, 0.5e6, 0.5e6); // sums to 150%
    }

    function utilFees(uint256, uint256) external pure returns (uint64, uint64) {
        return (0, 0);
    }

    function liqFee() external pure returns (uint24) {
        return 0.01e6;
    }
}

contract Repro_Fees is Base {
    Perp internal perp;

    function setUp() public override {
        super.setUp();
        (, perp,) = deployBeaconAndPerp();
    }

    /// rd1-H-04: Post-Swap Donation Misallocates LP Fees
    ///
    /// The protocol runs the Uniswap swap first, then computes the LP fee on the *entire*
    /// swap volume and hands it to the pool through a single post-swap `donate()`
    /// (PerpLogic.swap: `POOL_MANAGER.unlock(abi.encode(DONATE, abi.encode(sr.lpFeeAmt)))`).
    /// `donate()` credits fee growth to whatever liquidity is active at the *final* tick,
    /// not the liquidity that serviced the swap path. A maker who provided most of the
    /// liquidity actually traded through can therefore receive zero LP fees, while a maker
    /// active only at the final price receives the whole donation.
    ///
    /// Layout mirrors the finding's own example:
    ///   Maker A range ~[47.93, 52.13]  (contains the 50.0 start price; services 50 -> 52.13)
    ///   Maker B range ~[52.13, 60.03]  (only the tail 52.13 -> 52.15 trades through it)
    /// A long taker buy pushes the AMM from ~50 to just above 52.13, so at donation time the
    /// price sits inside Maker B and above Maker A. Maker A serviced the majority of the
    /// volume yet collects 0; Maker B collects the entire donated LP fee.
    function test_rd1_H_04_post_swap_donation_misallocates_lp_fees() public {
        address makerA = makeAddr("rd1_makerA");
        address makerB = makeAddr("rd1_makerB");
        address taker = makeAddr("rd1_taker");

        // Maker A: shallow liquidity spanning the current price up to the boundary tick 39540 (~52.13).
        uint256 makerAId = openMaker(perp, makerA, makerA, 1_000e6, 1e9, 36870, 39540);
        // Maker B: deep liquidity starting exactly at the boundary and extending up to ~60.
        uint256 makerBId = openMaker(perp, makerB, makerB, 5_000e6, 5e9, 39540, 40950);

        // Long taker buy of 4 perps. Crossing Maker A's upper tick needs ~2.92 perps, so the
        // price is pushed just past 52.13 into Maker B while Maker B (deep) barely moves it.
        uint256 takerId = openTaker(perp, taker, taker, 500e6, int256(4e6));

        // Realize each maker's accrued LP fees via a no-op liquidity adjust (liquidityDelta == 0
        // collects fees; with no time elapsed, funding/util time-fees are zero, so the margin
        // delta equals the collected LP fee exactly).
        uint128 aBefore = perp.positions(makerAId).margin;
        vm.prank(makerA);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerAId,
                marginDelta: 0,
                liquidityDelta: 0,
                amt0Limit: type(uint256).max,
                amt1Limit: type(uint256).max
            })
        );
        uint256 makerA_lpFees = perp.positions(makerAId).margin - aBefore;

        uint128 bBefore = perp.positions(makerBId).margin;
        vm.prank(makerB);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerBId,
                marginDelta: 0,
                liquidityDelta: 0,
                amt0Limit: type(uint256).max,
                amt1Limit: type(uint256).max
            })
        );
        uint256 makerB_lpFees = perp.positions(makerBId).margin - bBefore;

        // LP fee actually charged on the swap's executed volume (Fees mock LP fee = 1%).
        uint256 volume = FixedPointMathLib.abs(int256(perp.positions(takerId).delta.amount1()));
        uint256 lpFeeCharged = FixedPointMathLib.fullMulDivUp(volume, 0.01e6, 1e6);

        // Fixed (Mechanism E, lever 1): LP fees are attributed per segment to the liquidity that serviced the swap.
        // Maker A serviced the bulk of the path (50 -> 52.13) and now earns the majority; Maker B serviced only the
        // small tail past 52.13 and earns proportionally little — the reverse of the post-swap-donation misallocation,
        // which credited the entire fee to Maker B (active at the final tick). Total credited never exceeds the fee
        // charged (conservation; sub-wei dust may be floored off).
        assertGt(makerA_lpFees, 0, "Maker A (serviced the swap) now earns LP fees");
        assertGt(makerA_lpFees, makerB_lpFees, "the maker that serviced the majority earns the majority");
        assertLe(makerA_lpFees + makerB_lpFees, lpFeeCharged, "credited LP fees never exceed the fee charged");
        assertApproxEqAbs(makerA_lpFees + makerB_lpFees, lpFeeCharged, 2, "credited LP fees conserve the fee charged");
    }

    /// rd3-H-04: Unsafe Low-Fee Configurations Enable Profitable Atomic Self-Liquidation
    ///
    /// The fee module enforces a maximum fee but no minimum effective fee / joint-solvency
    /// constraint, so a market can be configured with market fees (creator/insurance/LP) at
    /// zero. With trading fees that low, a single actor can atomically:
    ///   1. open a long that satisfies the 10% initial-margin requirement,
    ///   2. open a *larger* short that moves the mark and makes the long liquidatable,
    ///   3. self-liquidate the long in the same transaction.
    /// Because market fees no longer offset the manipulation + liquidation incentives, the
    /// self-liquidation closes the long with negative equity that insurance cannot cover,
    /// leaving unbacked bad debt — value the attacker extracts via the opposing short and the
    /// liquidation fee.
    ///
    /// Note: the default mock Pricing dampens the mark by 50% and the default mock PriceImpact
    /// caps a single swap at 10%, which alone blocks the move. This test represents the unsafe
    /// *configuration* the finding is about (zero market fees + a permissive price-impact bound)
    /// and asserts the reachable solvency-invariant violation: bad debt created atomically by a
    /// self-induced, self-serviced liquidation. The exact dollar profit figure is not asserted.
    ///
    /// ATTRIBUTION (Mechanism E, verified — not forced). This PoC still PASSES with E applied, and
    /// that is correct: E's config lever is not the load-bearing fix here. The bad debt is a
    /// mark-manipulation + un-closeable-position solvency hole, not a fee shortfall — a minimum-fee
    /// floor would reject only this *specific* zero-fee config (the same attack survives with any
    /// tiny non-zero fee) and does not stop the mark crash that creates the debt, so E declines to
    /// force it. The real homes are:
    ///   * D (executable capacity): the 60-perp short is un-closeable, so D blocks it up front with
    ///     ShortUtilizationExceeded (confirmed on D's branch).
    ///   * A (index-anchored mark): the self-induced AMM crash cannot move the mark, so the long
    ///     never becomes liquidatable and no debt is created.
    ///   * Y (price-impact band): the permissive WidePriceImpact config is the swap-side enabler.
    /// E's lever-2 config validation legitimately closes the adjacent aggregate-fee vector (rd3-L-03,
    /// fees can never exceed swap volume); for this bad-debt PoC E is defense-in-depth at most.
    function test_rd3_H_04_low_fee_atomic_self_liquidation() public {
        // Deploy a market with zero market fees + no price-impact bound (default everything else).
        (, Perp p,) = deployBeaconAndPerp(
            IPricing(address(pricing)),
            IFunding(address(funding)),
            IFees(address(new ZeroMarketFees())),
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(new WidePriceImpact()))
        );

        address maker = makeAddr("rd3_maker");
        address attacker = makeAddr("rd3_attacker");

        // Deep victim liquidity over a wide band (~14 to ~100) so both swaps fill.
        openMaker(p, maker, maker, 6_000_000_000, 1e9, 26400, 46080);

        // 1. Attacker opens a long that satisfies the 10% initial-margin requirement.
        uint256 longId = openTaker(p, attacker, attacker, 70e6, int256(1e7));
        uint128 fullLong = uint128(uint256(int256(p.positions(longId).delta.amount0())));

        // Sanity: freshly opened, the long is healthy -> not liquidatable (reverts, no state change).
        vm.prank(attacker);
        vm.expectRevert(NotLiquidatable.selector);
        p.liquidateTaker(longId, attacker, fullLong);

        // 2. Attacker opens a larger short, crashing the AMM/mark and making the long liquidatable.
        openTaker(p, attacker, attacker, 500e6, int256(-6e7));

        // 3. Attacker self-liquidates the long in the same transaction (attacker is fee recipient).
        vm.prank(attacker);
        p.liquidateTaker(longId, attacker, fullLong);

        // Bug present: the atomic self-liquidation left unbacked bad debt in the market.
        uint128 badDebt = p.solvencyState().badDebt;
        assertGt(badDebt, 0, "atomic self-liquidation under zero market fees created bad debt");
    }

    /// rd3-L-03 (Mechanism E, lever 2 — FIX): the swap-fee limit must include the protocol fee.
    ///
    /// Baseline only bounds creator + insurance + LP fees against volume and adds the independently
    /// configured protocol fee on top, so the aggregate can exceed 100% of the swap's volume. E validates
    /// the full aggregate (creator + insurance + LP + cached protocol) at the swap consumption boundary and
    /// rejects a configuration that would charge more than the volume moved.
    function test_rd3_L_03_aggregate_swap_fee_cap_rejects_over_100_percent_config() public {
        (, Perp p,) = deployBeaconAndPerp(
            IPricing(address(pricing)),
            IFunding(address(funding)),
            IFees(address(new OverCapFees())), // creator+insurance+LP = 150% > 100%
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(priceImpact))
        );

        address maker = makeAddr("l03_maker");
        address taker = makeAddr("l03_taker");
        openMaker(p, maker, maker, 6_000_000_000, 1e9, 26400, 46080);

        // The very first taker swap prices fees against the over-cap config and reverts, so no swap can
        // ever charge more than its own volume. Baseline (no aggregate check) would accept the config.
        deal(USDC, taker, 500e6);
        vm.startPrank(taker);
        SafeTransferLib.safeApprove(USDC, address(p), 500e6);
        vm.expectRevert(AggregateSwapFeesTooHigh.selector);
        p.openTaker(OpenTakerParams({holder: taker, margin: 500e6, perpDelta: int256(1e6), amt1Limit: type(uint256).max}));
        vm.stopPrank();
    }
}
