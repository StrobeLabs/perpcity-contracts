// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PublishedPositionState} from "../../utils/PublishedPositionState.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {Fees as RealFees} from "src/modules/Fees.sol";
import {Pricing as RealPricing} from "src/modules/Pricing.sol";
import {Funding} from "src/modules/Funding.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

/// @dev Pins MakerAdjusted / MakerConverted / MakerBackstopped fee fields: swapLpFees, longUtilFees, and
/// shortUtilFees are disjoint parts of the settlement credit (`swapLpFees + long + short == combined`).
contract MakerUtilEventFeesTest is Base {
    using SafeTransferLib for address;

    Perp internal perp;
    PriceImpact internal band;
    uint256 internal midMakerId;
    uint256 internal supportMakerId;

    uint256 internal constant WIDE_BAND = 0.99e18;

    function setUp() public override {
        super.setUp();
        band = new PriceImpact(address(this), WIDE_BAND);
        modules.priceImpact = band;
        // Zero funding/swap/liq fees; utilization = utilization x 100% per day.
        modules.funding = new Funding(address(this), 0, WAD);
        modules.pricing = new RealPricing(address(this), 0);
        modules.fees = new RealFees(address(this), 0, 0, RealFees.LpFeeConfig(0, 0, 1, 0, 1e6), 0.8e18, WAD, WAD, 0);
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        deal(USDC, address(this), 1_000_000e6);
        USDC.safeApprove(address(perp), type(uint256).max);
        midMakerId = _maker(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY);
        // Second maker keeps physical close capacity when the first is fully liquidated.
        supportMakerId = _maker(MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, MAKER_2_LIQUIDITY);
    }

    function test_MakerAdjusted_ReportsLongUtilFeesOnly() public {
        uint256 below = _maker(38820, 38970, 10_000_000);
        _taker(100_000);
        skip(1 hours);

        uint256 pending = perp.previewPosition(below).pendingLpFees;
        assertGt(pending, 0, "expected long-side util earnings");

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, below);
        vm.recordLogs();
        _adjustMaker(below, 0);
        (uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees) =
            _decodeMakerAdjusted(_checkedLogs(below, publishedBefore));

        assertGt(longUtilFees, 0, "longUtilFees must reflect long-side util");
        assertEq(shortUtilFees, 0, "below-price maker earns no short util");
        assertEq(swapLpFees + longUtilFees + shortUtilFees, pending, "disjoint parts sum to combined credit");
    }

    function test_MakerAdjusted_ReportsShortUtilFeesOnly() public {
        uint256 above = _maker(39300, 39450, 10_000_000);
        _taker(-100_000);
        skip(1 hours);

        uint256 pending = perp.previewPosition(above).pendingLpFees;
        assertGt(pending, 0, "expected short-side util earnings");

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, above);
        vm.recordLogs();
        _adjustMaker(above, 0);
        (uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees) =
            _decodeMakerAdjusted(_checkedLogs(above, publishedBefore));

        assertEq(longUtilFees, 0, "above-price maker earns no long util");
        assertGt(shortUtilFees, 0, "shortUtilFees must reflect short-side util");
        assertEq(swapLpFees + longUtilFees + shortUtilFees, pending, "disjoint parts sum to combined credit");
    }

    function test_MakerBackstopped_ReportsUtilFees() public {
        _taker(TAKER_1_PERP_DELTA);
        skip(1 hours);

        uint256 pending = perp.previewPosition(midMakerId).pendingLpFees;
        assertGt(pending, 0, "expected util before mark move");

        // Larger dislocation than liquidation: backstop threshold sits below liq.
        updateBeacon(INITIAL_INDEX * 2);
        perp.touch();

        pending = perp.previewPosition(midMakerId).pendingLpFees;
        assertGt(pending, 0, "util still pending at backstop");

        deal(USDC, address(this), BACKSTOP_MARGIN);
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, midMakerId);
        vm.recordLogs();
        perp.backstopMaker(midMakerId, BACKSTOP_MARGIN, address(this), EXPIRE_AFTER);

        (uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees) =
            _decodeMakerBackstopped(_checkedLogs(midMakerId, publishedBefore));
        assertTrue(longUtilFees > 0 || shortUtilFees > 0, "backstop must report util earned this settlement");
        assertEq(swapLpFees + longUtilFees + shortUtilFees, pending, "disjoint parts sum to combined credit");
        assertTrue(supportMakerId != 0);
    }

    function test_MakerConverted_OnLiquidation_ReportsUtilFees() public {
        _taker(TAKER_1_PERP_DELTA);
        skip(1 hours);

        uint256 pending = perp.previewPosition(midMakerId).pendingLpFees;
        assertGt(pending, 0, "expected util before mark move");

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        pending = perp.previewPosition(midMakerId).pendingLpFees;
        assertGt(pending, 0, "util still pending at liquidation");

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, midMakerId);
        vm.recordLogs();
        perp.liquidateMaker(midMakerId, address(this), fullMakerLiquidity(midMakerId));

        Vm.Log[] memory logs = _checkedLogs(midMakerId, publishedBefore);
        (bool converted, uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees) = _decodeMakerConverted(logs);
        uint128 closedMargin;
        if (!converted) {
            (swapLpFees, longUtilFees, shortUtilFees, closedMargin) = _decodeMakerClosed(logs);
            assertEq(closedMargin, 0, "full close margin is post-payout 0");
        }
        assertTrue(longUtilFees > 0 || shortUtilFees > 0, "liquidation must report util fees");
        assertEq(swapLpFees + longUtilFees + shortUtilFees, pending, "disjoint parts sum to combined credit");
    }

    function test_MakerAdjusted_BothUtilSidesRetainFlooringDust() public {
        _taker(100_000);
        _taker(-100_000);
        skip(3601);
        uint256 pending = perp.previewPosition(midMakerId).pendingLpFees;
        uint128 marginBefore = perp.positions(midMakerId).margin;
        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, midMakerId);
        vm.recordLogs();
        _adjustMaker(midMakerId, 0);
        (uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees) =
            _decodeMakerAdjusted(_checkedLogs(midMakerId, publishedBefore));
        assertGt(longUtilFees, 0, "long utilization credited");
        assertGt(shortUtilFees, 0, "short utilization credited");
        assertEq(swapLpFees + longUtilFees + shortUtilFees, pending, "parts retain all rounding dust");
        assertEq(perp.positions(midMakerId).margin, marginBefore + pending, "credit counted once");
        // Swap fees are zero in this fixture, so the residual is exclusively independent-flooring dust.
        assertEq(swapLpFees, 1, "one atom carried by combined flooring");
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    function _maker(int24 lower, int24 upper, uint128 liquidity) internal returns (uint256) {
        return perp.openMaker(
            OpenMakerParams(
                address(this),
                MAKER_1_MARGIN,
                lower,
                upper,
                liquidity,
                type(uint256).max,
                type(uint256).max,
                EXPIRE_AFTER
            )
        );
    }

    function _taker(int256 amount) internal returns (uint256) {
        return perp.openTaker(
            OpenTakerParams(address(this), TAKER_1_MARGIN, amount, amount > 0 ? type(uint256).max : 0, 0, EXPIRE_AFTER)
        );
    }

    function _adjustMaker(uint256 id, int128 liquidity) internal {
        perp.adjustMaker(
            AdjustMakerParams(
                id,
                0,
                liquidity,
                liquidity > 0 ? type(uint256).max : 0,
                liquidity > 0 ? type(uint256).max : 0,
                EXPIRE_AFTER
            )
        );
    }

    function fullMakerLiquidity(uint256 posId) internal view returns (uint128) {
        return perp.makerDetails(posId).liquidity;
    }

    function _decodeMakerAdjusted(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees)
    {
        (, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerAdjusted.selector);
        assertTrue(ok, "MakerAdjusted emitted");
        (,,, uint256 swapLp, uint256 longU, uint256 shortU,,,) =
            abi.decode(log.data, (int128, int128, int256, uint256, uint256, uint256, BalanceDelta, int256, uint128));
        return (swapLp, longU, shortU);
    }

    function _decodeMakerBackstopped(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees)
    {
        (, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerBackstopped.selector);
        assertTrue(ok, "MakerBackstopped emitted");
        (,, int256 funding, uint256 swapLp, uint256 longU, uint256 shortU,) =
            abi.decode(log.data, (uint128, address, int256, uint256, uint256, uint256, uint128));
        funding;
        return (swapLp, longU, shortU);
    }

    function _decodeMakerConverted(Vm.Log[] memory logs)
        internal
        view
        returns (bool found, uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees)
    {
        (, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerConverted.selector);
        if (!ok) return (false, 0, 0, 0);
        (,,, uint256 swapLp, uint256 longU, uint256 shortU,,,) =
            abi.decode(log.data, (int128, int128, int256, uint256, uint256, uint256, BalanceDelta, int256, uint128));
        return (true, swapLp, longU, shortU);
    }

    function _decodeMakerClosed(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 swapLpFees, uint256 longUtilFees, uint256 shortUtilFees, uint128 margin)
    {
        (, Vm.Log memory log, bool ok) = _logBySig(logs, IPerp.MakerClosed.selector);
        assertTrue(ok, "MakerClosed emitted");
        (,,, uint256 swapLp, uint256 longU, uint256 shortU,,, uint128 m) =
            abi.decode(log.data, (int128, int128, int256, uint256, uint256, uint256, BalanceDelta, int256, uint128));
        return (swapLp, longU, shortU, m);
    }

    function _checkedLogs(uint256 posId, PublishedPositionState.State memory beforeState)
        internal
        returns (Vm.Log[] memory logs)
    {
        logs = vm.getRecordedLogs();
        PublishedPositionState.check(perp, posId, beforeState, logs);
    }

    function _logBySig(Vm.Log[] memory logs, bytes32 sig)
        internal
        view
        returns (uint256 idx, Vm.Log memory found, bool ok)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == sig) return (i, logs[i], true);
        }
    }
}
