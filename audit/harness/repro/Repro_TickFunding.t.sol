// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MIN_OPENING_MARGIN, Q96} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {ZeroSwapOutput} from "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @title Repro_TickFunding
/// @notice Flip PoCs for Mechanism F. Each test asserts the FIXED behavior: it PASSES with Mechanism F
///         applied and FAILS when the src fix is reverted to the pre-audit baseline (bug present).
///         The rd2-C-01 tick-replay flip (funding conservation) lives in Repro_TickFundingFlip.t.sol.
contract Repro_TickFunding is Base {
    Perp internal perp;

    function setUp() public override {
        super.setUp();
        (, perp,) = deployBeaconAndPerp();
    }

    /// rd2-C-02 / rd3-M-21: Dust maker liquidity hides residual exposure from OI and margin checks.
    ///
    /// BASELINE (bug): removing nearly all liquidity but leaving nonzero dust keeps `adjustMaker()` in the
    /// maker branch — `updateOpenInterest()` is skipped and `valPnl()` uses only the dust liquidity value as
    /// the margin denominator, so the residual directional `delta.amount0()` stays off taker OI (short OI == 0)
    /// and outside taker utilization, while collateral is withdrawn behind the dust.
    ///
    /// FIXED (Mechanism F): a dust-liquidity position that still carries a directional residual is force-
    /// converted to the taker it effectively is. The maker record is deleted (liquidity 0), the residual short
    /// is booked into side-specific OI via `updateOpenInterest` (so it now consumes short capacity and pays
    /// short utilization), and taker margin ratios apply. This test asserts the fixed outcome, so it PASSES
    /// with F and FAILS on the reverted baseline (short OI stays 0, liquidity stays 1).
    function test_rd2_C_02_dust_maker_hides_exposure() public {
        // 1. Maker supplies wide-range liquidity straddling the current price.
        uint256 makerId = openMaker(perp); // [36870, 40950], liquidity 1e8, margin 200e6

        // TUNING: a second maker over the same range supplies standing long capacity. Without it, the
        // exploit maker is the ONLY capacity source, so removing its liquidity to dust drops global
        // long capacity below the taker's long OI and `updateCapacity` reverts LongUtilizationExceeded
        // before the exploit state is reached. The residual-short hiding bug is independent of this
        // second maker; it just keeps the taker's OI within capacity after the dust removal.
        openMaker(perp, OPEN_MAKER_CALLER, OPEN_MAKER_CALLER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        // 2. A taker opens a LONG, pushing price up and leaving the exploit maker net SHORT inventory.
        openTaker(perp, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA); // +0.4 perp

        skip(1 minutes); // accrue nonzero cumulatives

        OpenInterest memory oiBefore = perp.openInterest();
        // The only exposure so far is the taker's long; there is no short open interest.
        assertEq(oiBefore.short, 0);

        // 3. Maker removes ALL BUT 1 unit of liquidity (dust) and withdraws half its collateral in the
        //    same call. Removal returns almost all pooled tokens, leaving a residual short in pos.delta.
        uint256 makerHolderBalBefore = usdc.balanceOf(MAKER_HOLDER);
        int128 dustRemoval = -(int128(LIQUIDITY) - 1); // final maker.liquidity == 1

        AdjustMakerParams memory params = AdjustMakerParams({
            posId: makerId,
            marginDelta: -100e6, // withdraw collateral while exposure is hidden
            liquidityDelta: dustRemoval,
            amt0Limit: 0,
            amt1Limit: 0
        });

        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(params);

        Maker memory md = perp.makerDetails(makerId);
        Position memory pos = perp.positions(makerId);
        OpenInterest memory oiAfter = perp.openInterest();

        // FIXED: the dust-liquidity maker carrying a directional residual was force-converted to a taker...
        assertEq(md.liquidity, 0, "maker force-converted: no dust maker liquidity remains (baseline: 1)");
        // ...it still holds the real directional (short) perp inventory...
        assertTrue(pos.delta.amount0() < 0, "residual short retained through conversion");
        // ...which is now BOOKED into side-specific taker open interest (baseline hid it: short OI == 0)...
        uint256 residualShort = uint256(uint128(-pos.delta.amount0()));
        assertEq(uint256(oiAfter.short), residualShort, "residual short now on taker OI == |residual|");
        assertGt(oiAfter.short, 0, "residual short is on taker OI (baseline: 0, hidden)");

        // rd3-M-21: the residual is now a taker on the short-utilization books (its last-util cumulative was
        // stamped from the nonzero global cumulative at conversion). Baseline leaves it a maker, so the taker
        // record is empty and this is 0 — it never pays taker short utilization.
        Taker memory tk = perp.takerDetails(makerId);
        assertGt(tk.lastShortUtilPaymentsX96, 0, "converted residual is on the taker short-utilization books");
    }

    /// rd3-L-12: Stop swap steps that produce zero output.
    ///
    /// BASELINE (bug): a nonzero exact-input short can fill with zero quote output and an unchanged sqrt
    /// price (Q64.96 rounding across dust / very-high-liquidity ranges), minting real short OI and liability
    /// for no observable price/quote response. FIXED (Mechanism F): `swap()` reverts `ZeroSwapOutput` when a
    /// nonzero perp fill returns `amount1 == 0`. This test asserts the revert, so it PASSES with F and FAILS
    /// on the reverted baseline (the zero-consideration short would go through).
    function test_rd3_L_12_zero_output_short_halted() public {
        // At a very low price level (tick -120000, price ~6e-6) the quote per perp is far below one atom, so a
        // small short's executed quote (amount1) rounds to zero while the perp leg (amount0) fills — the exact
        // zero-output swap step. Build such a market and drive that short.
        int24 t = -120000;
        uint160 sqrtLo = TickMath.getSqrtPriceAtTick(t);
        uint160 sqrtHi = TickMath.getSqrtPriceAtTick(t + 1);
        uint160 mid = uint160((uint256(sqrtLo) + uint256(sqrtHi)) / 2);
        uint256 index = FixedPointMathLib.fullMulDiv(mid, mid, Q96);

        IBeacon beacon = deployAndRegisterBeacon(index);
        Modules memory m = Modules({
            beacon: beacon,
            fees: IFees(address(fees)),
            funding: IFunding(address(funding)),
            marginRatios: IMarginRatios(address(marginRatios)),
            priceImpact: IPriceImpact(address(priceImpact)),
            pricing: IPricing(address(pricing))
        });
        Perp p2 = Perp(
            perpFactory.createPerp(
                FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, m, EMA_WINDOW, keccak256("rd3-L-12")
            )
        );
        openMaker(p2, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, t - 3000, t + 3000);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(p2), TAKER_MARGIN);
        // FIXED: reverts ZeroSwapOutput. BASELINE: the short fills with amount1 == 0, minting short OI/liability
        // for no consideration.
        vm.expectRevert(ZeroSwapOutput.selector);
        p2.openTaker(OpenTakerParams({holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: -100, amt1Limit: 0}));
        vm.stopPrank();
    }
}
