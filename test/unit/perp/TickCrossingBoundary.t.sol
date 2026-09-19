// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {Modules} from "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";

/// @dev Regression coverage for the zero-for-one tick-crossing replay when the pre-swap tick sits
/// exactly on an initialized maker boundary. The replay previously started its search at
/// `snap.tick - 1`, skipping that boundary, leaving its funding/LP outside-growth stale, and
/// mis-allocating LP fees between the two adjacent maker ranges (the at-boundary maker earned 0).
contract TickCrossingBoundaryTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    int24 internal constant T = 39120; // 30-multiple boundary near the default index tick (39122)
    int24 internal constant LOWER = 38700; // maker A range: [LOWER, T]
    int24 internal constant UPPER = 39540; // maker B range: [T, UPPER]
    uint128 internal constant LIQ = 335000000;

    Perp internal perp;

    function setUp() public override {
        super.setUp();
        // Initialize the pool comfortably inside tick T so slot0.tick == T (the geometric midpoint of
        // T's price range keeps integer-flooring robustly on T). beacon index = sqrtMid(T)^2 / Q96.
        uint256 spLo = TickMath.getSqrtPriceAtTick(T);
        uint256 spHi = TickMath.getSqrtPriceAtTick(T + 1);
        uint256 spMid = spLo + (spHi - spLo) / 2;
        uint256 indexX96 = spMid.fullMulDiv(spMid, Q96);

        IdentityBeacon beacon = new IdentityBeacon(ecdsaVerifier, indexX96);
        Modules memory m = modules;
        m.beacon = beacon;
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, "tickcross", openWithdrawalConfig()
            )
        );

        (int24 tick,,,) = perp.poolState();
        assertEq(tick, T, "pool must initialize with slot0.tick exactly on boundary T");
    }

    /// @dev With `snap.tick == T` (an initialized boundary) and a zero-for-one swap that descends
    /// through it, both adjacent makers must keep their share of the LP fee. Pre-fix the boundary was
    /// skipped and maker B (whose range starts at T) earned nothing.
    function test_zeroForOneCrossingBoundary_allocatesFeesToBothMakers() public {
        uint256 makerA = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, LOWER, T, LIQ);
        uint256 makerB = _openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, T, UPPER, LIQ);

        (int24 tickPre,,,) = perp.poolState();
        assertEq(tickPre, T, "snap.tick still on the initialized boundary after makers open");

        Position memory aBefore = perp.positions(makerA);
        Position memory bBefore = perp.positions(makerB);

        uint256 takerId = _openTaker(-0.3e6); // zero-for-one, descends through T

        (int24 tickPost,,,) = perp.poolState();
        assertLt(tickPost, T, "swap must descend through the boundary");

        uint256 lpFeeCharged = _lpFeeCharged(perp.positions(takerId));

        _settleMaker(makerA, MAKER_1_HOLDER);
        _settleMaker(makerB, MAKER_2_HOLDER);

        uint256 aFee = perp.positions(makerA).margin - aBefore.margin;
        uint256 bFee = perp.positions(makerB).margin - bBefore.margin;

        // Maker B supplied the liquidity for the slice swapped while price was inside tick T (above the
        // boundary). Skipping the boundary mis-credited that slice entirely to maker A, leaving B at 0.
        assertGt(bFee, 0, "at-boundary maker B must earn the pre-crossing slice");
        assertGt(aFee, 0, "below-boundary maker A earns the post-crossing slice");
        assertLe(aFee + bFee, lpFeeCharged, "maker fees cannot exceed the LP fee charged");
    }

    /// @dev Guards the break-condition half of the fix: when `snap.tick == T` is an initialized
    /// boundary but the swap stays above `sqrtP(T)`, the boundary must NOT be crossed (no over-cross),
    /// so the below-boundary maker is never credited and settlement does not revert.
    function test_zeroForOneStayingAboveBoundary_doesNotCross() public {
        uint256 makerA = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, LOWER, T, LIQ);
        uint256 makerB = _openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, T, UPPER, LIQ);

        Position memory aBefore = perp.positions(makerA);
        Position memory bBefore = perp.positions(makerB);

        _openTaker(-0.001e6); // small zero-for-one, stays inside tick T (boundary not crossed)

        (int24 tickPost,,,) = perp.poolState();
        assertEq(tickPost, T, "small swap stays within the starting tick (boundary not crossed)");

        _settleMaker(makerA, MAKER_1_HOLDER);
        _settleMaker(makerB, MAKER_2_HOLDER);

        uint256 aFee = perp.positions(makerA).margin - aBefore.margin;
        uint256 bFee = perp.positions(makerB).margin - bBefore.margin;

        assertEq(aFee, 0, "below-boundary maker A must not be credited when the boundary is not crossed");
        assertGt(bFee, 0, "active maker B earns the in-range fee");
    }

    // ---- helpers ----

    function _openMaker(address opener, address holder, int24 tl, int24 tu, uint128 liq)
        internal
        returns (uint256 posId)
    {
        deal(USDC, opener, 400e6);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), 400e6);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: 400e6,
                tickLower: tl,
                tickUpper: tu,
                liquidity: liq,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _openTaker(int256 perpDelta) internal returns (uint256 posId) {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_1_MARGIN,
                perpDelta: perpDelta,
                amt1Limit: perpDelta < 0 ? 0 : MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(perpDelta),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _settleMaker(uint256 posId, address holder) internal {
        vm.prank(holder);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );
    }

    function _lpFeeCharged(Position memory taker) internal view returns (uint256) {
        uint256 volume = taker.delta.amount1().abs();
        (uint24 creatorFee, uint24 insuranceFee,) = FEES.fees(0, PricePair(0, 0), PricePair(0, 0));
        uint256 nonLp = volume.fullMulDivUp(creatorFee, E6) + volume.fullMulDivUp(insuranceFee, E6)
            + volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint256 total = TAKER_1_MARGIN - taker.margin;
        return total - nonLp;
    }
}
