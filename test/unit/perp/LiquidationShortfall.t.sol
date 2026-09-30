// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {IMarginRatios} from "src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {SettableMarginRatios} from "../../utils/PerpTestModules.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract SettableBand is IPriceImpact {
    uint256 public sqrtMin;
    uint256 public sqrtMax = type(uint160).max;

    function setBand(uint256 sqrtMin_, uint256 sqrtMax_) external {
        (sqrtMin, sqrtMax) = (sqrtMin_, sqrtMax_);
    }

    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256) external view returns (uint256, uint256) {
        return (sqrtMin, sqrtMax);
    }
}

/// @dev V4 rounds a short's sale in the pool's favour, so the book above fills less than the ledger credited. A full
/// liquidation must still close the short without new liquidity, writing off only depth the ledger alone held.
contract LiquidationShortfallTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    // below the genesis price (~$39.92 - ~$47.93): the only maker in the book
    int24 internal constant BELOW_TICK_LOWER = 36870;
    int24 internal constant BELOW_TICK_UPPER = 38700;
    uint128 internal constant BELOW_LIQUIDITY = 100000000;
    int256 internal constant SHORT_SIZE = -0.2e6;
    uint128 internal constant SIZE = 0.2e6;

    /* HELPERS */

    function createPerp(Modules memory mods) internal returns (Perp) {
        return Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), mods, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function openMakerAt(Perp perp, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 posId)
    {
        OpenMakerParams memory params = maker1Params;
        (params.tickLower, params.tickUpper, params.liquidity) = (tickLower, tickUpper, liquidity);
        fundAndApprove(perp, MAKER_1_OPENER, params.margin);
        vm.prank(MAKER_1_OPENER);
        posId = perp.openMaker(params);
    }

    function openShort(Perp perp) internal returns (uint256 shortId) {
        OpenTakerParams memory params = taker2Params;
        params.perpDelta = SHORT_SIZE;
        params.maxTotalFee = boundUSwapFee(SHORT_SIZE);
        fundAndApprove(perp, TAKER_2_OPENER, params.margin);
        vm.prank(TAKER_2_OPENER);
        shortId = perp.openTaker(params);
    }

    function openBook(Modules memory mods) internal returns (Perp perp, uint256 shortId) {
        perp = createPerp(mods);
        openMakerAt(perp, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);
        shortId = openShort(perp);
    }

    function reduce(Perp perp, address holder, uint256 posId, int256 perpDelta) internal {
        vm.prank(holder);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 0,
                maxTotalFee: type(uint256).max,
                reduceOnly: true,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function fundAndApprove(Perp perp, address who, uint256 amount) internal {
        deal(USDC, who, amount);
        vm.prank(who);
        USDC.safeApprove(address(perp), amount);
    }

    /// @dev Index +50% for a week: the short's settled margin and equity go negative.
    function drain(Perp perp) internal {
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();
    }

    function liquidateFull(Perp perp, uint256 posId) internal returns (Vm.Log[] memory logs) {
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, SIZE);
        logs = vm.getRecordedLogs();
    }

    function takerClosedSwap(Perp perp, Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (,, sr,,) = abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256));
            }
        }
    }

    function accountedDeficit(Perp perp, Vm.Log[] memory logs) internal pure returns (uint256 deficit) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == IPerp.BadDebtAccounted.selector) {
                (deficit,,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint128));
            }
        }
    }

    /// @dev Closed short's equity: quote leg after the fill, less the unfilled remainder at mark.
    function closedEquity(PositionPreview memory pv, int256 quoteBefore, SwapResult memory sr, uint256 liqFee)
        internal
        pure
        returns (int256 equity, uint256 remainder)
    {
        remainder = SIZE - uint256(int256(sr.delta.amount0()));
        equity = pv.settledMargin - sr.totalFeeAmt - int256(liqFee) + quoteBefore + sr.delta.amount1()
            - int256(remainder.fullMulDiv(pv.markPrice, Q96));
    }

    /* WRITE-OFF */

    function test_liquidateTaker_FullShort_WritesOffUnfillableRemainder() public {
        (Perp perp, uint256 shortId) = openBook(modules);
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertEq(shortClose, SIZE, "the ledger credits the whole sale");

        drain(perp);
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        assertTrue(pv.liquidatable);

        // no smaller size works: the book cannot fill the full close, and a partial leaves negative margin
        vm.prank(TAKER_2_HOLDER);
        vm.expectRevert(Errors.InsufficientLiquidityToFill.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: shortId,
                marginDelta: 0,
                perpDelta: int256(uint256(SIZE)),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: type(uint256).max,
                reduceOnly: true,
                deadline: EXPIRE_AFTER
            })
        );
        vm.prank(LIQUIDATOR);
        vm.expectRevert(Errors.NegativeMargin.selector);
        perp.liquidateTaker(shortId, LIQUIDATION_FEE_RECIPIENT, SIZE - 1);

        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        assertEq(perp.openInterest().short, 0);
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, takerClosedSwap(perp, logs), 0);
        assertEq(remainder, 1, "one atom written off");
        assertEq(accountedDeficit(perp, logs), uint256(-equity), "deficit includes the remainder at mark");
        (, shortClose) = perp.physicalCloseCapacity();
        assertEq(shortClose, 0, "the ledger-only depth is gone");
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER), "stops at the top of the book");
    }

    /// @dev Adjacent narrow ranges: each crossed segment rounds separately, so more than one atom goes unfilled.
    function test_liquidateTaker_FullShort_FragmentedBook_WritesOffPerSegmentRounding() public {
        Perp perp = createPerp(modules);
        (int24 tick,,,) = perp.poolState();
        int24 upper = tick - tick % TICK_SPACING;
        for (uint256 i = 0; i < 6; i++) {
            openMakerAt(perp, upper - TICK_SPACING, upper, 200000000);
            upper -= TICK_SPACING;
        }
        uint256 shortId = openShort(perp);
        drain(perp);

        PositionPreview memory pv = perp.previewPosition(shortId);
        assertLt(pv.settledMargin, 0);
        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, takerClosedSwap(perp, logs), 0);
        assertGt(remainder, 1);
        assertEq(accountedDeficit(perp, logs), uint256(-equity));
    }

    function test_liquidateTaker_FullShort_WriteOffPaysOwnerRemainingEquity() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        Modules memory mods = modules;
        mods.marginRatios = IMarginRatios(address(ratios));
        (Perp perp, uint256 shortId) = openBook(mods);

        // makes the solvent short liquidatable
        ratios.setTakerMarginRatios(6e6, 5e6, 0.02e6);
        PositionPreview memory pv = perp.previewPosition(shortId);
        assertTrue(pv.liquidatable);
        assertGt(pv.equity, 0);

        int256 quoteBefore = perp.positions(shortId).delta.amount1();
        uint256 ownerBefore = USDC.balanceOf(TAKER_2_HOLDER);
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        uint256 liqFee = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        assertGt(liqFee, 0);
        (int256 equity, uint256 remainder) = closedEquity(pv, quoteBefore, takerClosedSwap(perp, logs), liqFee);
        assertEq(remainder, 1);
        assertEq(USDC.balanceOf(TAKER_2_HOLDER) - ownerBefore, uint256(equity), "owner pays the remainder at mark");
        assertEq(perp.solvencyState().badDebt, 0);
    }

    function test_liquidateTaker_FullShort_FillsInFull_WhenBookHasDepth() public {
        Perp perp = createPerp(modules);
        openMakerAt(perp, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY);
        uint256 shortId = openShort(perp);
        drain(perp);

        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        assertEq(takerClosedSwap(perp, logs).delta.amount0(), int128(SIZE), "nothing written off");
    }

    /// @dev Real depth parked beyond the band edge stays covered by the ledger, so it cannot block the write-off.
    function test_liquidateTaker_FullShort_WritesOff_DespiteLiquidityBeyondBand() public {
        (Perp perp, uint256 shortId) = openBook(modules);
        // above the post-drain band edge (mark ~$67.5 * 1.1)
        openMakerAt(perp, 43200, 43500, 10000000);
        drain(perp);

        Vm.Log[] memory logs = liquidateFull(perp, shortId);

        assertEq(perp.positionOwner(shortId), address(0));
        assertEq(SIZE - uint256(int256(takerClosedSwap(perp, logs).delta.amount0())), 1);
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(shortClose, uint256(perp.fundingState().inventoryX96) >> 96, "the far range stays covered");
    }

    /* THE BAND STILL BINDS */

    function test_liquidateTaker_FullShort_Reverts_WhenBandCutsRealDepth() public {
        SettableBand band = new SettableBand();
        Modules memory mods = modules;
        mods.priceImpact = IPriceImpact(address(band));
        (Perp perp, uint256 shortId) = openBook(mods);
        drain(perp);

        // halfway back up the range: most of the short's own sale is out of reach
        (, uint160 sqrtPrice,,) = perp.poolState();
        band.setBand(0, (uint256(sqrtPrice) + TickMath.getSqrtPriceAtTick(BELOW_TICK_UPPER)) / 2);
        vm.prank(LIQUIDATOR);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        perp.liquidateTaker(shortId, LIQUIDATION_FEE_RECIPIENT, SIZE);
    }

    function test_liquidateTaker_FullShort_Reverts_WhenBandExcludesAnyBuy() public {
        SettableBand band = new SettableBand();
        Modules memory mods = modules;
        mods.priceImpact = IPriceImpact(address(band));
        (Perp perp, uint256 shortId) = openBook(mods);
        drain(perp);

        (, uint160 sqrtPrice,,) = perp.poolState();
        band.setBand(0, sqrtPrice);
        vm.prank(LIQUIDATOR);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        perp.liquidateTaker(shortId, LIQUIDATION_FEE_RECIPIENT, SIZE);
    }

    /* LONG-CLOSE ROOM */

    /// @dev The round trip leaves the long-close ledger an atom below the room the pool really holds. A maker exit
    /// must not let that gap erase the survivors' room, or a one-atom long can block later maker liquidations.
    function test_liquidateMaker_OneAtomLong_CannotStrandSurvivorRoom() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        Modules memory mods = modules;
        mods.marginRatios = IMarginRatios(address(ratios));
        Perp perp = createPerp(mods);
        openMakerAt(perp, 38670, 38700, 7000); // the survivor: ~1.5 atoms of room
        uint256 bookId = openMakerAt(perp, 38700, 39090, 5e8);

        uint256 shortId = openShort(perp);
        reduce(perp, TAKER_2_HOLDER, shortId, int256(uint256(SIZE)) - 1);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: bookId, marginDelta: 0, liquidityDelta: -5e8, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );

        // a one-atom long bought from a fresh ask; the ask above keeps short-close depth for the target's residual
        uint256 targetId = openMakerAt(perp, 39090, 39120, 1e9);
        openMakerAt(perp, 39120, 39390, 1e9);
        OpenTakerParams memory params = taker1Params;
        (params.perpDelta, params.maxTotalFee) = (1, type(uint256).max);
        fundAndApprove(perp, TAKER_1_OPENER, params.margin);
        vm.prank(TAKER_1_OPENER);
        uint256 longId = perp.openTaker(params);

        ratios.setMakerMarginRatios(16e6, 15e6, 0.8e6);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(targetId, LIQUIDATION_FEE_RECIPIENT, 1e9);
        reduce(perp, TAKER_1_HOLDER, longId, -1);

        assertEq(perp.makerDetails(targetId).liquidity, 0);
        assertEq(perp.positionOwner(longId), address(0), "the long closed into the survivor's room");
    }
}
