// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MAX_METADATA_BYTES} from "../../../src/libraries/Constants.sol";
import {MetadataTooLong, LongUtilizationExceeded} from "../../../src/libraries/Errors.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";

/// @title Repro_QVW
/// @notice Fix-verification for the Q/V/W batch (all Info/Low). These tests assert the *post-fix* behavior; the
///         baseline (pre-fix) outcome noted on each test was confirmed by reverting the corresponding hunk.
///
///         - rd2-L-02 (Q): settled preview views (previewMaker/previewTaker) match the write-path settlement exactly.
///         - rd3-I-15 (Q): metadata length is bounded at creation and in the setters.
///         - rd2-I-13 (W): a capacity-exceeding openTaker fails on an early utilization check before the swap.
contract Repro_QVW is Base {
    using SafeTransferLib for address;

    IBeacon internal beacon;
    Perp internal perp;

    address internal makerHolder = makeAddr("previewMaker");
    address internal takerHolder = makeAddr("previewTaker");

    function setUp() public override {
        super.setUp();
        (beacon, perp,) = deployBeaconAndPerp();
    }

    /* ------------------------------------------------------------------ */
    /* rd2-L-02 — settled preview matches settlement                       */
    /* ------------------------------------------------------------------ */

    /// The taker preview must return exactly what the next settling call would compute. We open a taker, let time
    /// pass so funding/utilization accrue lazily, read previewTaker, then settle with a no-op adjustTaker and compare.
    function test_Q_rd2L02_previewTaker_matchesSettlement() public {
        // Deep maker so the taker can open and stay comfortably healthy across the accrual window.
        openMaker(perp, makeAddr("deepMaker"), makeAddr("deepMaker"), 100_000e6, 1.5e9, TICK_LOWER, TICK_UPPER);
        uint256 posId = openTaker(perp, takerHolder, takerHolder, 5_000e6, TAKER_LONG_PERP_DELTA);

        skip(3 days);

        TakerPreview memory pv = perp.previewTaker(posId);
        assertGt(pv.pendingUtil, 0, "expected nonzero pending utilization after 3 days");
        assertTrue(pv.healthy, "position should still be healthy");

        // No-op settle at the SAME block/timestamp: settled margin must equal the preview.
        vm.prank(takerHolder);
        perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: 0, perpDelta: 0, amt1Limit: 0}));

        assertEq(perp.positions(posId).margin, pv.margin, "previewTaker.margin != settled margin");
    }

    /// The maker preview must include pending LP fees read from the pool. We open a maker, drive taker volume through
    /// its range to accrue LP fees, let time pass, read previewMaker, then settle with a no-op adjustMaker and compare.
    function test_Q_rd2L02_previewMaker_matchesSettlement() public {
        uint256 makerId = openMaker(perp, makerHolder, makerHolder, 100_000e6, 1.5e9, TICK_LOWER, TICK_UPPER);

        // Taker volume through the maker's range generates LP fees owed to the maker.
        openTaker(perp, takerHolder, takerHolder, 5_000e6, LARGE_LONG_PERP_DELTA);
        skip(2 days);

        MakerPreview memory pv = perp.previewMaker(makerId);
        assertGt(pv.pendingLpFees, 0, "expected nonzero pending LP fees");
        assertTrue(pv.healthy, "maker should still be healthy");

        vm.prank(makerHolder);
        perp.adjustMaker(
            AdjustMakerParams({posId: makerId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );

        assertEq(perp.makerDetails(makerId).liquidity, 1.5e9, "maker liquidity should be unchanged");
        assertEq(perp.positions(makerId).margin, pv.margin, "previewMaker.margin != settled margin");
    }

    /* ------------------------------------------------------------------ */
    /* rd3-I-15 — metadata length is bounded                               */
    /* ------------------------------------------------------------------ */

    /// A symbol at the bound is accepted; one byte over reverts. Baseline: unbounded, both accepted.
    function test_Q_rd3I15_setSymbol_boundsLength() public {
        vm.prank(FEE_RECIPIENT); // market owner (see deployBeaconAndPerp)
        perp.setSymbol(_str(MAX_METADATA_BYTES));

        vm.prank(FEE_RECIPIENT);
        vm.expectRevert(MetadataTooLong.selector);
        perp.setSymbol(_str(MAX_METADATA_BYTES + 1));
    }

    /// Permissionless factory creation also bounds metadata. Baseline: unbounded 120KB symbols were storable.
    function test_Q_rd3I15_createPerp_boundsSymbol() public {
        Modules memory m = _currentModules();
        vm.expectRevert(MetadataTooLong.selector);
        perpFactory.createPerp(
            FEE_RECIPIENT, MARKET_NAME, _str(MAX_METADATA_BYTES + 1), MARKET_TOKEN_URI, m, EMA_WINDOW, keccak256("x")
        );
    }

    /* ------------------------------------------------------------------ */
    /* rd2-I-13 — openTaker utilization check is hoisted before the swap   */
    /* ------------------------------------------------------------------ */

    /// A grossly over-capacity open reverts with the utilization error. With the hoist it fails on the early check
    /// before any swap work; baseline reverts only after executing the swap path. We assert the selector and that the
    /// failure is cheap enough to only be reachable on the pre-swap path.
    function test_W_rd2I13_openTaker_earlyUtilizationRevert() public {
        // Small, shallow maker => tiny capacity.
        openMaker(perp, makeAddr("smallMaker"), makeAddr("smallMaker"), 200e6, 1e8, TICK_LOWER, TICK_UPPER);

        address taker = makeAddr("overTaker");
        uint128 margin = 5_000e6;
        deal(USDC, taker, margin);
        vm.startPrank(taker);
        USDC.safeApprove(address(perp), margin);

        OpenTakerParams memory p =
            OpenTakerParams({holder: taker, margin: margin, perpDelta: 100e6, amt1Limit: MAX_AMT1_IN});

        uint256 g0 = gasleft();
        try perp.openTaker(p) {
            fail();
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), LongUtilizationExceeded.selector, "wrong revert");
        }
        uint256 used = g0 - gasleft();
        // The early pre-swap check reverts well under the cost of executing the swap path first (~119k on baseline).
        assertLt(used, 60_000, "utilization revert did not short-circuit before the swap");
    }

    /* ------------------------------------------------------------------ */

    function _currentModules() internal view returns (Modules memory m) {
        (
            IBeacon b,
            IFees f,
            IFunding fu,
            IMarginRatios mr,
            IPriceImpact pi,
            IPricing pr
        ) = perp.modules();
        m = Modules({beacon: b, fees: f, funding: fu, marginRatios: mr, priceImpact: pi, pricing: pr});
    }

    function _str(uint256 n) internal pure returns (string memory) {
        bytes memory b = new bytes(n);
        for (uint256 i; i < n; ++i) {
            b[i] = "a";
        }
        return string(b);
    }
}
