// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @dev End-to-end enforcement of the per-market hard cap on accounted TVL: every fresh USDC ingress path
/// reverts once it would push totalMargin + fee buckets + reserved escrow past the cap, while egress, risk
/// reduction, liquidation, and guardian recovery are never blocked. Markets with the default (unlimited)
/// cap behave exactly as before.
contract TvlCapTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    uint256 internal constant TVL_CAP = 150e6;
    uint48 internal constant WINDOW = 1 days;

    Perp public perp;
    WithdrawalController public controller;
    uint256 public makerPosId;
    uint256 public takerPosId;

    function setUp() public override {
        super.setUp();

        // Unlimited instant bucket so payouts stay instant and cap effects are isolated from exit limiting.
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        controller = WithdrawalController(perp.withdrawalController());
        vm.prank(PERP_OWNER);
        perp.lowerTvlCap(TVL_CAP);

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function lowerCapTo(uint256 newCap) internal {
        vm.prank(PERP_OWNER);
        perp.lowerTvlCap(newCap);
    }

    function adjustTakerMargin(int128 marginDelta) internal {
        if (marginDelta > 0) {
            deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
            vm.prank(TAKER_1_HOLDER);
            USDC.safeApprove(address(perp), uint128(marginDelta));
        }
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: marginDelta,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function adjustMakerMargin(int128 marginDelta) internal {
        if (marginDelta > 0) {
            deal(USDC, MAKER_1_HOLDER, uint128(marginDelta));
            vm.prank(MAKER_1_HOLDER);
            USDC.safeApprove(address(perp), uint128(marginDelta));
        }
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId,
                marginDelta: marginDelta,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
    }

    /// @dev Crashes the index and settles funding until the taker is below its backstop margin ratio.
    function crashTakerBelowBackstop() internal {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();
    }

    /* ACCOUNTING */

    function test_accountedTvl_EqualsDepositsDespiteFeeReclassification() public view {
        // taker open accrued swap fees into the buckets; reclassification must not change the sum
        FeeFund memory fees = perp.feeFund();
        assertGt(uint256(fees.creatorFees) + uint256(fees.insurance), 0, "taker open accrued fees");
        assertApproxEqAbs(
            perp.accountedTvl(),
            uint256(MAKER_1_MARGIN) + TAKER_1_MARGIN,
            2,
            "accounted TVL tracks deposits exactly (rounding dust only)"
        );
    }

    function test_accountedTvl_DeltaEqualsDepositAcrossFeeBearingOpen() public {
        uint256 tvlBefore = perp.accountedTvl();

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        perp.openTaker(taker2Params);
        vm.stopPrank();

        assertEq(perp.accountedTvl() - tvlBefore, TAKER_2_MARGIN, "ingress moves TVL by exactly the deposit");
    }

    /* INGRESS PATHS REVERT AT THE CAP */

    function test_openMaker_RevertsWhenCapExceeded() public {
        // headroom is TVL_CAP - ~110e6 = ~40e6; a second 100e6 maker cannot fit
        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openMaker(maker2Params);
        vm.stopPrank();
    }

    function test_openTaker_RevertsWhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN - 1);

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openTaker(taker2Params);
        vm.stopPrank();
    }

    function test_openTaker_ExactlyAtCapSucceeds() public {
        lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN);

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        perp.openTaker(taker2Params);
        vm.stopPrank();

        assertEq(perp.accountedTvl(), perp.tvlCap(), "market filled exactly to the cap");
    }

    function test_adjustMakerDeposit_RevertsWhenCapExceeded() public {
        // use the full 40e6 headroom under the seeded cap: large enough that the admitted deposit
        // also clears the maker margin-ratio gate, so the success leg isolates the cap
        uint128 headroom = (TVL_CAP - perp.accountedTvl()).toUint128();
        uint128 over = headroom + 1;

        deal(USDC, MAKER_1_HOLDER, over);
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), over);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId,
                marginDelta: int128(over),
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        adjustMakerMargin(int128(headroom)); // the exact remaining headroom still fits
    }

    function test_adjustTakerDeposit_RevertsWhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + 1e6);

        deal(USDC, TAKER_1_HOLDER, 2e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 2e6);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 2e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        adjustTakerMargin(1e6); // the exact remaining headroom still fits
    }

    function test_backstopTaker_RevertsWhenCapExceeded() public {
        crashTakerBelowBackstop();
        lowerCapTo(perp.accountedTvl());

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopTaker(takerPosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();
    }

    function test_backstopMaker_RevertsWhenCapExceeded() public {
        // rallies drown the maker's short inventory; same scenario as the BackstopMaker suite
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();
        lowerCapTo(perp.accountedTvl());

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopMaker(makerPosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();
    }

    function test_donate_RevertsWhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + 5e6);

        deal(USDC, PERP_OWNER, 11e6);
        vm.startPrank(PERP_OWNER);
        USDC.safeApprove(address(perp), 11e6);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.donate(6e6);
        perp.donate(5e6); // the exact remaining headroom still fits
        vm.stopPrank();
    }

    /* EGRESS AND RISK REDUCTION ARE NEVER BLOCKED */

    function test_egress_UnaffectedAtCap() public {
        lowerCapTo(perp.accountedTvl()); // zero headroom

        uint256 balanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        adjustTakerMargin(-1e6);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), balanceBefore + 1e6, "withdrawal unaffected at the cap");

        vm.prank(PERP_OWNER);
        perp.collectCreatorFees(makeAddr("FEE_SINK"));

        int256 closeDelta = -position(perp, takerPosId).delta.amount0();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(takerPosId), address(0), "full close unaffected at the cap");
    }

    function test_liquidation_UnaffectedAtCap() public {
        crashTakerBelowBackstop();
        lowerCapTo(perp.accountedTvl());

        uint128 perpAmount = int256(position(perp, takerPosId).delta.amount0()).abs().toUint128();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
        assertEq(perp.positionOwner(takerPosId), address(0), "full market cannot block liquidation");
    }

    function test_insuranceConsumption_DoesNotChangeAccountedTvl() public {
        crashTakerBelowBackstop();
        uint80 insuranceBefore = perp.feeFund().insurance;
        uint256 tvlBefore = perp.accountedTvl();
        uint256 usdcBefore = USDC.balanceOf(address(perp));

        uint128 perpAmount = int256(position(perp, takerPosId).delta.amount0()).abs().toUint128();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);

        assertGt(perp.solvencyState().badDebt, 0, "scenario produced bad debt");
        assertLt(perp.feeFund().insurance, insuranceBefore, "insurance was consumed covering the loss");
        assertEq(
            tvlBefore - perp.accountedTvl(),
            usdcBefore - USDC.balanceOf(address(perp)),
            "accounted TVL changed only by actual egress, not by insurance consumption"
        );
    }

    /* ESCROW INTERACTION */

    /// @dev Escrowed claims are treated as already exited: queuing a payout lowers accounted TVL and frees
    /// ingress headroom, exactly like an instant payout would.
    function test_queuedClaim_ExitsAccountedTvl() public {
        lowerCapTo(perp.accountedTvl() + 1e6);
        vm.prank(PERP_OWNER);
        controller.lowerRateLimit(0, 0);

        uint256 tvlBefore = perp.accountedTvl();
        adjustTakerMargin(-2e6); // queues: totalMargin down, reserved up
        assertEq(controller.totalReserved(), 2e6, "withdrawal escrowed");
        assertEq(perp.accountedTvl(), tvlBefore - 2e6, "queued payout leaves accounted custody");

        // headroom grew by the escrowed amount: 1e6 + 2e6, so a 2e6 re-deposit is admitted
        deal(USDC, TAKER_1_HOLDER, 2e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 2e6);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 2e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        assertEq(perp.accountedTvl(), tvlBefore, "re-deposit consumed the freed headroom");

        skip(WINDOW);
        controller.release(1);
        assertEq(perp.accountedTvl(), tvlBefore, "releasing the matured claim never touches accounted TVL");
    }

    /// @dev A claim reduction moves already-exited escrow to the market owner: accounted TVL is untouched
    /// and the cap can never block recovery. Re-injecting those funds later (a donation or a refund routed
    /// back in) is fresh ingress and is capped like any other.
    function test_reduceClaim_LeavesTvlUntouchedAndIsNeverBlockedByCap() public {
        vm.prank(PERP_OWNER);
        controller.lowerRateLimit(0, 0);
        adjustTakerMargin(-2e6);
        lowerCapTo(perp.accountedTvl()); // zero headroom: recovery must still work

        uint256 ownerBefore = USDC.balanceOf(PERP_OWNER);
        uint256 tvlBefore = perp.accountedTvl();
        vm.startPrank(PERP_OWNER);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 1e6, bytes32("evidence"));
        vm.stopPrank();

        assertEq(controller.totalReserved(), 1e6, "reserved shrank by the removed amount");
        assertEq(USDC.balanceOf(PERP_OWNER), ownerBefore + 1e6, "removed amount paid to the market owner");
        assertEq(perp.accountedTvl(), tvlBefore, "reduction moves escrow, not accounted custody");
    }

    /* UNACCOUNTED SURPLUS */

    function test_rawTransfer_ConsumesNoHeadroom() public {
        lowerCapTo(perp.accountedTvl() + 5e6);

        uint256 tvlBefore = perp.accountedTvl();
        deal(USDC, DONOR, 100e6);
        vm.prank(DONOR);
        USDC.safeTransfer(address(perp), 100e6);
        assertEq(perp.accountedTvl(), tvlBefore, "raw transfers are unaccounted surplus");

        adjustTakerMargin(5e6); // full headroom still available
    }

    /* GOVERNANCE */

    function test_lowerTvlCap_OwnerOnlyAndMustDecrease() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.lowerTvlCap(1e6);

        lowerCapTo(120e6);
        assertEq(perp.tvlCap(), 120e6);

        vm.prank(PERP_OWNER);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        perp.lowerTvlCap(120e6);
    }

    function test_setTvlCap_RaiseRequiresTimelock_ThenAdmitsBlockedDeposit() public {
        lowerCapTo(perp.accountedTvl()); // zero headroom

        deal(USDC, TAKER_1_HOLDER, 1e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 1e6);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 1e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        uint256 raisedCap = perp.accountedTvl() + 50e6;
        vm.expectRevert(Errors.NotGovernor.selector);
        perp.setTvlCap(raisedCap);

        executeViaGovernor(address(perp), abi.encodeCall(Perp.setTvlCap, (raisedCap)));
        assertEq(perp.tvlCap(), raisedCap);

        adjustTakerMargin(1e6); // previously blocked deposit now admitted
    }

    function test_createPerp_StartsUncapped_OwnerLowersImmediately() public {
        Perp seeded = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("seeded"),
                openWithdrawalConfig()
            )
        );
        assertEq(seeded.tvlCap(), type(uint256).max, "markets start uncapped");

        vm.prank(PERP_OWNER);
        seeded.lowerTvlCap(42e6);
        assertEq(seeded.tvlCap(), 42e6);
    }

    /* DEFAULTS AND ISOLATION */

    function test_uncappedMarket_BehavesAsBefore() public {
        Perp openPerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("open-market"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(openPerp), MAKER_1_MARGIN);
        uint256 posId = openPerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_1_HOLDER, 100_000e6);
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(openPerp), 100_000e6);
        openPerp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 100_000e6,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function test_marketIsolation_IndependentCaps() public {
        Perp perpB = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("market-b"),
                openWithdrawalConfig()
            )
        );
        vm.prank(PERP_OWNER);
        perpB.lowerTvlCap(TVL_CAP);

        lowerCapTo(perp.accountedTvl()); // market A is full

        // market B admits deposits against its own untouched cap and counts only its own TVL
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perpB), MAKER_1_MARGIN);
        perpB.openMaker(maker1Params);
        vm.stopPrank();

        assertEq(perpB.tvlCap(), TVL_CAP);
        assertApproxEqAbs(perpB.accountedTvl(), MAKER_1_MARGIN, 2, "market B counts only its own custody");

        // market A remains blocked
        deal(USDC, TAKER_1_HOLDER, 1e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 1e6);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 1e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }
}
