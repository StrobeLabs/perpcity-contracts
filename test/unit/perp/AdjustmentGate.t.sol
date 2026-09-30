// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SettableMarginRatios} from "../../utils/PerpTestModules.sol";

/// @dev The exposure-aware adjustment gate and live margin-ratio semantics: any new exposure or any
/// withdrawal must meet the live initial ratio on cash-backed admission equity (unrealized profit is
/// never opening collateral, however many calls ago it appeared), genuine repairs — a reduction or a
/// deposit, with no withdrawal — may proceed below it as long as health does not worsen, and
/// eligibility everywhere tracks the module's current tuple rather than values stored at open.
/// Ratios are mutated mid-test through SettableMarginRatios to separate the gate's behavior from
/// the market state that produced it.
contract AdjustmentGateTest is Base {
    using SafeTransferLib for address;

    Perp public perp;
    SettableMarginRatios public settableRatios;
    uint256 public maker1PosId;

    function setUp() public override {
        super.setUp();

        settableRatios = new SettableMarginRatios();
        modules.marginRatios = settableRatios;
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        maker1PosId = perp.openMaker(maker1Params);
        vm.stopPrank();
    }

    /// @dev Opens the standard 0.4-perp long with 10 USDC margin (~48% health at the default 10%
    /// taker initial ratio), leaving plenty of room to raise the live initial ratio above it.
    function _openTaker1() internal returns (uint256 posId) {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        posId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    /// @dev Raises the live taker initial ratio above the standard position's health, so the
    /// position sits below initial margin without any market move.
    function _raiseTakerInitAboveHealth() internal {
        settableRatios.setTakerMarginRatios(0.6e6, 0.05e6, 0.02e6);
    }

    /// @dev Mirrors PerpLogic.isHealthy for readable threshold assertions.
    function isHealthy(int256 equity, uint256 value, uint24 ratio) internal pure returns (bool) {
        if (equity <= 0) return ratio == 0;
        return uint256(equity) * E6 / value >= ratio;
    }

    /* TAKER GATE */

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenIncreasingExposureWithoutMargin() public {
        uint256 posId = _openTaker1();
        _raiseTakerInitAboveHealth();

        // health (~46%) is below the live initial ratio (60%): a same-side increase with
        // marginDelta == 0 must be held to the initial ratio, not the liquidation ratio
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: 0.01e6,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(0.01e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenFlippingSide() public {
        uint256 posId = _openTaker1();
        _raiseTakerInitAboveHealth();

        // a long-to-short flip is a new position on the opposite side even at equal size, so it
        // requires the live initial ratio
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: -0.8e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-0.8e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenWithdrawingWithoutReduction() public {
        uint256 posId = _openTaker1();
        _raiseTakerInitAboveHealth();

        // withdrawing margin without reducing exposure is not a repair: it must meet the live
        // initial ratio, which this position no longer does
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: -0.5e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustTaker_PartialCloseBelowInitial() public {
        uint256 posId = _openTaker1();
        _raiseTakerInitAboveHealth();
        assertFalse(perp.previewPosition(posId).meetsInitialMargin, "position sits below the live initial ratio");
        int128 perpBefore = position(perp, posId).delta.amount0();

        // a small reduction keeps post-health below the initial ratio, so it can only pass through
        // the health-non-worsening repair branch
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: -0.02e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-0.02e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(position(perp, posId).delta.amount0(), perpBefore - 0.02e6);
        assertFalse(perp.previewPosition(posId).meetsInitialMargin, "repair does not require reaching initial");
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenPartialCloseWithdrawsBelowInitial() public {
        uint256 posId = _openTaker1();
        _raiseTakerInitAboveHealth();

        // closing 25% while withdrawing is not a repair: the withdrawal must meet the live initial
        // ratio, which this position does not
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: -2e6,
                perpDelta: -0.1e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-0.1e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustTaker_PartialCloseWithWithdrawalAboveInitial() public {
        uint256 posId = _openTaker1();
        assertTrue(perp.previewPosition(posId).meetsInitialMargin, "open position meets the live initial ratio");
        int128 perpBefore = position(perp, posId).delta.amount0();
        uint256 balanceBefore = USDC.balanceOf(TAKER_1_HOLDER);

        // the same style of reduction plus a small withdrawal, without raising the initial ratio:
        // the end state still meets initial margin, so the admission branch admits it
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: -0.1e6,
                perpDelta: -0.1e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-0.1e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(position(perp, posId).delta.amount0(), perpBefore - 0.1e6);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), balanceBefore + 0.1e6);
        assertTrue(perp.previewPosition(posId).meetsInitialMargin, "withdrawal left the position above initial");
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenWithdrawalWorsensHealthBelowInitial() public {
        uint256 posId = _openTaker1();
        _raiseTakerInitAboveHealth();

        // a larger withdrawal on the same reduction is also rejected: any withdrawal below the
        // initial ratio fails the admission check
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: -3.5e6,
                perpDelta: -0.1e6,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(-0.1e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustTaker_AddMarginBelowInitial() public {
        uint256 posId = _openTaker1();
        _raiseTakerInitAboveHealth();
        uint128 marginBefore = position(perp, posId).margin;

        // a pure top-up repairs an under-margined position without having to reach the initial ratio
        deal(USDC, TAKER_1_HOLDER, 1e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 1e6);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 1e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        assertEq(position(perp, posId).margin, marginBefore + 1e6);
        assertFalse(perp.previewPosition(posId).meetsInitialMargin);
    }

    /* CASH-BACKED ADMISSION */

    function test_openTaker_Reverts_MarginRatioTooLow_WhenExecutionBasisFinancesMargin() public {
        // the index doubles before the AMM moves, so the frozen index-anchored mark sits at 100 while
        // the long executes near 51: ~39 USDC of favorable basis appears on a 0.8-perp open whose
        // initial margin requirement is 8 USDC
        updateBeacon(INITIAL_INDEX * 2);

        OpenTakerParams memory params = OpenTakerParams({
            holder: TAKER_1_HOLDER,
            margin: 6e6,
            perpDelta: 0.8e6,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(0.8e6),
            deadline: EXPIRE_AFTER
        });
        deal(USDC, TAKER_1_OPENER, 6e6);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), 6e6);
        // net margin (~5.5 after swap fees) is below the 8 USDC requirement once the favorable
        // basis is excluded; counting the basis would have let ~5.5 of margin carry an 80 USDC value
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.openTaker(params);
        vm.stopPrank();

        // the same open with real collateral covering the requirement passes
        params.margin = 9e6;
        deal(USDC, TAKER_1_OPENER, 9e6);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), 9e6);
        perp.openTaker(params);
        vm.stopPrank();
    }

    function test_openTaker_AdverseExecutionBasisCounts() public {
        // a short executed below a slightly raised mark carries ~2 USDC of adverse basis, which
        // must reduce the opening equity even though margin alone would satisfy the requirement
        updateBeacon(INITIAL_INDEX * 21 / 20);

        OpenTakerParams memory params = OpenTakerParams({
            holder: TAKER_2_HOLDER,
            margin: 6e6,
            perpDelta: -0.8e6,
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(-0.8e6),
            deadline: EXPIRE_AFTER
        });
        deal(USDC, TAKER_2_OPENER, 6e6);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), 6e6);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.openTaker(params);
        vm.stopPrank();
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenSplitOpenReusesEarlierBasis() public {
        // same dislocation as the one-call open above; excluding only the basis created by the
        // current call would let the first call's ~20 USDC of basis become "existing PnL" and
        // fund the second half, admitting on 6 USDC what a single 0.8-perp open rejects
        updateBeacon(INITIAL_INDEX * 2);

        OpenTakerParams memory params = OpenTakerParams({
            holder: TAKER_1_HOLDER,
            margin: 6e6,
            perpDelta: 0.4e6,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(0.4e6),
            deadline: EXPIRE_AFTER
        });
        deal(USDC, TAKER_1_OPENER, 6e6);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), 6e6);
        uint256 posId = perp.openTaker(params);
        vm.stopPrank();

        PositionPreview memory pv = perp.previewPosition(posId);
        assertGt(pv.unrealizedPnl, 0, "first call carries favorable basis");
        assertTrue(pv.meetsInitialMargin, "cash alone covers the half-size position");

        AdjustTakerParams memory increase = AdjustTakerParams({
            posId: posId,
            marginDelta: 0,
            perpDelta: 0.4e6,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(0.4e6),
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(increase);

        // the same increase passes once real collateral covers the full-size requirement
        increase.marginDelta = 3e6;
        deal(USDC, TAKER_1_HOLDER, 3e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 3e6);
        perp.adjustTaker(increase);
        vm.stopPrank();
        assertEq(position(perp, posId).delta.amount0(), 0.8e6);
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenUnrealizedProfitBacksAdmission() public {
        uint256 posId = _openTaker1();

        // the index doubles and the mark follows: ~10 USDC of unrealized profit lifts economic
        // health to ~66% while cash alone covers ~32% of value; a live initial ratio of 50% sits
        // between them, so only a profit-crediting gate would admit these actions
        updateBeacon(INITIAL_INDEX * 2);
        settableRatios.setTakerMarginRatios(0.5e6, 0.05e6, 0.02e6);
        PositionPreview memory pv = perp.previewPosition(posId);
        assertGt(pv.unrealizedPnl, 0);
        assertTrue(isHealthy(pv.equity, pv.value, 0.5e6), "economic health clears the live initial ratio");
        assertFalse(isHealthy(pv.settledMargin, pv.value, 0.5e6), "cash alone does not");
        assertFalse(pv.meetsInitialMargin, "preview reports the cash-backed admission test");

        // a withdrawal without an exposure reduction is admission-only: rejected
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: -1e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        // so is a same-side increase with no new cash, however small (a buy converges on the
        // raised mark, so price impact does not interfere)
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: 0.01e6,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(0.01e6),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustTaker_UnrealizedLossCountsAgainstAdmission() public {
        uint256 posId = _openTaker1();

        // the index drops 20%: cash alone is ~54% of value but cash plus the ~2 USDC loss is
        // ~43%; a live initial ratio of 48% sits between them, so losses must be what rejects
        updateBeacon(INITIAL_INDEX * 8 / 10);
        settableRatios.setTakerMarginRatios(0.48e6, 0.05e6, 0.02e6);
        PositionPreview memory pv = perp.previewPosition(posId);
        assertLt(pv.unrealizedPnl, 0);
        assertTrue(isHealthy(pv.settledMargin, pv.value, 0.48e6), "cash alone clears the live initial ratio");
        assertFalse(pv.meetsInitialMargin, "the loss pulls admission equity below it");

        // a withdrawal is the swap-free admission path (an increase here would move the AMM away
        // from the lowered mark and trip price impact first); cash after it still clears 48%,
        // cash plus the loss does not
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: -0.5e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    /* MAKER GATE */

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenAddingLiquidityBelowInitial() public {
        // maker1 opened at ~101% health; raising the live maker initial ratio above it makes any
        // liquidity addition (new exposure) fail the initial-ratio branch
        settableRatios.setMakerMarginRatios(2e6, 0.9e6, 0.8e6);

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: 0,
                liquidityDelta: 1000,
                amt0Limit: MAX_AMT0_IN,
                amt1Limit: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustMaker_PartialLiquidityRemovalBelowInitial() public {
        settableRatios.setMakerMarginRatios(2e6, 0.9e6, 0.8e6);
        uint128 liquidityBefore = makerDetails(perp, maker1PosId).liquidity;

        // reducing exposure is a repair: allowed below the initial ratio because health does not worsen
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: 0,
                liquidityDelta: -1000,
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(makerDetails(perp, maker1PosId).liquidity, liquidityBefore - 1000);
    }

    function test_adjustMaker_AddMarginBelowInitial() public {
        settableRatios.setMakerMarginRatios(2e6, 0.9e6, 0.8e6);
        uint128 marginBefore = position(perp, maker1PosId).margin;

        deal(USDC, MAKER_1_HOLDER, 1e6);
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 1e6);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: 1e6,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        assertEq(position(perp, maker1PosId).margin, marginBefore + 1e6);
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenWithdrawingWithoutReductionBelowInitial() public {
        settableRatios.setMakerMarginRatios(2e6, 0.9e6, 0.8e6);

        // under the stored-snapshot semantics this withdrawal was judged against the open-time
        // initial ratio (100%) and passed; the live raised ratio must govern instead
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: -1e6,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustMaker_Reverts_MarginRatioTooLow_WhenWithdrawingWithLiquidityReductionBelowInitial() public {
        settableRatios.setMakerMarginRatios(2e6, 0.9e6, 0.8e6);

        // halving the liquidity while withdrawing is not a repair once the position is below the
        // live initial ratio
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: -20e6,
                liquidityDelta: -int128(MAKER_1_LIQUIDITY / 2),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_adjustMaker_WithdrawWithLiquidityReduction_AboveInitial() public {
        assertTrue(perp.previewPosition(maker1PosId).meetsInitialMargin, "open maker meets the live initial ratio");
        uint256 balanceBefore = USDC.balanceOf(MAKER_1_HOLDER);

        // the same style of liquidity reduction plus a small withdrawal, at the open-time ratio:
        // shrinking the range leaves enough margin that the end state still meets initial margin
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: maker1PosId,
                marginDelta: -1e6,
                liquidityDelta: -int128(MAKER_1_LIQUIDITY / 2),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(USDC.balanceOf(MAKER_1_HOLDER), balanceBefore + 1e6);
        assertEq(makerDetails(perp, maker1PosId).liquidity, MAKER_1_LIQUIDITY - MAKER_1_LIQUIDITY / 2);
        assertTrue(perp.previewPosition(maker1PosId).meetsInitialMargin, "withdrawal left the maker above initial");
    }

    /* LIVE RATIOS IN LIQUIDATION, BACKSTOP, AND PREVIEW */

    function test_liquidateTaker_UsesLiveRatios() public {
        uint256 posId = _openTaker1();

        // healthy against the open-time tuple: not liquidatable
        assertFalse(perp.previewPosition(posId).liquidatable);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, uint128(uint256(TAKER_1_PERP_DELTA)));

        // raising the live liquidation threshold above the position's health makes the existing
        // position immediately eligible; a stored snapshot would still report NotLiquidatable
        settableRatios.setTakerMarginRatios(0.6e6, 0.55e6, 0.02e6);
        assertTrue(perp.previewPosition(posId).liquidatable);

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, uint128(uint256(TAKER_1_PERP_DELTA)));
        assertEq(perp.positionOwner(posId), address(0), "full liquidation closes the position");
    }

    function test_backstopTaker_UsesLiveRatios() public {
        uint256 posId = _openTaker1();

        assertFalse(perp.previewPosition(posId).backstoppable);
        deal(USDC, address(this), BACKSTOP_MARGIN);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopTaker(posId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);

        // raising the live backstop threshold above the position's health exposes it to seizure;
        // the restoration gate reads the same live tuple's liquidation ratio
        settableRatios.setTakerMarginRatios(0.6e6, 0.55e6, 0.5e6);
        assertTrue(perp.previewPosition(posId).backstoppable);

        perp.backstopTaker(posId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        assertEq(perp.positionOwner(posId), BACKSTOP_RECIPIENT, "backstop reassigns ownership");
    }
}
