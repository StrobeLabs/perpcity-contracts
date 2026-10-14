// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

/// @dev End-to-end enforcement of the per-market hard cap on accounted TVL: every fresh USDC ingress path
/// reverts once it would push totalMargin + fee buckets + reserved escrow past the cap, while egress, risk
/// reduction, liquidation, and guardian recovery are never blocked. Markets with the default (unlimited)
/// cap behave exactly as before.
contract TvlCapTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    uint256 internal constant TVL_CAP = 150e6;
    uint48 internal constant WINDOW = 1 days;

    WithdrawalController public controller;

    function setUp() public override {
        super.setUp();

        // Unlimited instant bucket so payouts stay instant and cap effects are isolated from exit limiting.
        controller = WithdrawalController(perp.withdrawalController());
        vm.prank(users.perpOwner);
        perp.lowerTvlCap(TVL_CAP);

        openMaker1();
        openTaker1();
    }

    function lowerCapTo(uint256 newCap) internal {
        vm.prank(users.perpOwner);
        perp.lowerTvlCap(newCap);
    }

    function adjustTakerMargin(int128 marginDelta) internal {
        if (marginDelta > 0) deal(USDC, users.taker1, uint128(marginDelta));
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, marginDelta));
    }

    function adjustMakerMargin(int128 marginDelta) internal {
        if (marginDelta > 0) deal(USDC, users.maker1, uint128(marginDelta));
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, marginDelta));
    }

    /// @dev Crashes the index and settles funding until the taker is below its backstop margin ratio.
    function crashTakerBelowBackstop() internal {
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);
    }

    /* ACCOUNTING */

    function test_accountedTvl_EqualsDepositsDespiteFeeReclassification() public view {
        // taker open accrued swap fees into the buckets; reclassification must not change the sum
        FeeFund memory feeFund = perp.feeFund();
        assertGt(uint256(feeFund.creatorFees) + uint256(feeFund.insurance), 0, "taker open accrued fees");
        assertApproxEqAbs(
            perp.accountedTvl(),
            uint256(MAKER_1_MARGIN) + TAKER_1_MARGIN,
            2,
            "accounted TVL tracks deposits exactly (rounding dust only)"
        );
    }

    function test_accountedTvl_DeltaEqualsDepositAcrossFeeBearingOpen() public {
        uint256 tvlBefore = perp.accountedTvl();

        openTaker2();

        assertEq(perp.accountedTvl() - tvlBefore, TAKER_2_MARGIN, "ingress moves TVL by exactly the deposit");
    }

    /* INGRESS PATHS REVERT AT THE CAP */

    function test_openMaker_RevertsWhenCapExceeded() public {
        // headroom is TVL_CAP - ~110e6 = ~40e6; a second 100e6 maker cannot fit
        deal(USDC, users.maker2, MAKER_2_MARGIN);
        vm.prank(users.maker2);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openMaker(maker2Params());
    }

    function test_openTaker_RevertsWhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN - 1);

        deal(USDC, users.taker2, TAKER_2_MARGIN);
        vm.prank(users.taker2);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openTaker(taker2Params());
    }

    function test_openTaker_ExactlyAtCapSucceeds() public {
        lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN);

        openTaker2();

        assertEq(perp.accountedTvl(), perp.tvlCap(), "market filled exactly to the cap");
    }

    function test_adjustMakerDeposit_RevertsWhenCapExceeded() public {
        // use the full 40e6 headroom under the seeded cap: large enough that the admitted deposit
        // also clears the maker margin-ratio gate, so the success leg isolates the cap
        uint128 headroom = (TVL_CAP - perp.accountedTvl()).toUint128();
        uint128 over = headroom + 1;

        deal(USDC, users.maker1, over);
        vm.prank(users.maker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustMaker(makerMarginParams(posIds.maker1, int128(over)));

        adjustMakerMargin(int128(headroom)); // the exact remaining headroom still fits
    }

    function test_adjustTakerDeposit_RevertsWhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + 1e6);

        deal(USDC, users.taker1, 2e6);
        vm.prank(users.taker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 2e6));

        adjustTakerMargin(1e6); // the exact remaining headroom still fits
    }

    function test_backstopTaker_RevertsWhenCapExceeded() public {
        crashTakerBelowBackstop();
        lowerCapTo(perp.accountedTvl());

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.prank(users.backstopper);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_RevertsWhenCapExceeded() public {
        // rallies drown the maker's short inventory; same scenario as the BackstopMaker suite
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);
        lowerCapTo(perp.accountedTvl());

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.prank(users.backstopper);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_donate_RevertsWhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + 5e6);

        deal(USDC, users.perpOwner, 11e6);
        vm.startPrank(users.perpOwner);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.donate(6e6);
        perp.donate(5e6); // the exact remaining headroom still fits
        vm.stopPrank();
    }

    /* EGRESS AND RISK REDUCTION ARE NEVER BLOCKED */

    function test_egress_UnaffectedAtCap() public {
        lowerCapTo(perp.accountedTvl()); // zero headroom

        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        adjustTakerMargin(-1e6);
        assertEq(USDC.balanceOf(users.taker1), balanceBefore + 1e6, "withdrawal unaffected at the cap");

        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);

        int256 closeDelta = -position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.positionOwner(posIds.taker1), address(0), "full close unaffected at the cap");
    }

    function test_liquidation_UnaffectedAtCap() public {
        crashTakerBelowBackstop();
        lowerCapTo(perp.accountedTvl());

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);
        assertEq(perp.positionOwner(posIds.taker1), address(0), "full market cannot block liquidation");
    }

    function test_insuranceConsumption_DoesNotChangeAccountedTvl() public {
        crashTakerBelowBackstop();
        uint80 insuranceBefore = perp.feeFund().insurance;
        uint256 tvlBefore = perp.accountedTvl();
        uint256 usdcBefore = USDC.balanceOf(address(perp));

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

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
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);

        uint256 tvlBefore = perp.accountedTvl();
        adjustTakerMargin(-2e6); // queues: totalMargin down, reserved up
        assertEq(controller.totalReserved(), 2e6, "withdrawal escrowed");
        assertEq(perp.accountedTvl(), tvlBefore - 2e6, "queued payout leaves accounted custody");

        // headroom grew by the escrowed amount: 1e6 + 2e6, so a 2e6 re-deposit is admitted
        deal(USDC, users.taker1, 2e6);
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 2e6));

        assertEq(perp.accountedTvl(), tvlBefore, "re-deposit consumed the freed headroom");

        skip(WINDOW);
        controller.release(1);
        assertEq(perp.accountedTvl(), tvlBefore, "releasing the matured claim never touches accounted TVL");
    }

    /// @dev A claim reduction moves already-exited escrow to the market owner: accounted TVL is untouched
    /// and the cap can never block recovery. Re-injecting those funds later (a donation or a refund routed
    /// back in) is fresh ingress and is capped like any other.
    function test_reduceClaim_LeavesTvlUntouchedAndIsNeverBlockedByCap() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        adjustTakerMargin(-2e6);
        lowerCapTo(perp.accountedTvl()); // zero headroom: recovery must still work

        uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
        uint256 tvlBefore = perp.accountedTvl();
        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 1e6, bytes32("evidence"));
        vm.stopPrank();

        assertEq(controller.totalReserved(), 1e6, "reserved shrank by the removed amount");
        assertEq(USDC.balanceOf(users.perpOwner), ownerBefore + 1e6, "removed amount paid to the market owner");
        assertEq(perp.accountedTvl(), tvlBefore, "reduction moves escrow, not accounted custody");
    }

    /* UNACCOUNTED SURPLUS */

    function test_rawTransfer_ConsumesNoHeadroom() public {
        lowerCapTo(perp.accountedTvl() + 5e6);

        uint256 tvlBefore = perp.accountedTvl();
        deal(USDC, users.donor, 100e6);
        vm.prank(users.donor);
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

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        perp.lowerTvlCap(120e6);
    }

    function test_setTvlCap_RaiseRequiresTimelock_ThenAdmitsBlockedDeposit() public {
        lowerCapTo(perp.accountedTvl()); // zero headroom

        deal(USDC, users.taker1, 1e6);
        vm.prank(users.taker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 1e6));

        uint256 raisedCap = perp.accountedTvl() + 50e6;
        vm.expectRevert(Errors.NotGovernor.selector);
        perp.setTvlCap(raisedCap);

        executeViaGovernor(address(perp), abi.encodeCall(Perp.setTvlCap, (raisedCap)));
        assertEq(perp.tvlCap(), raisedCap);

        adjustTakerMargin(1e6); // previously blocked deposit now admitted
    }

    function test_createPerp_StartsUncapped_OwnerLowersImmediately() public {
        Perp seeded = createPerp(modules);
        assertEq(seeded.tvlCap(), type(uint256).max, "markets start uncapped");

        vm.prank(users.perpOwner);
        seeded.lowerTvlCap(42e6);
        assertEq(seeded.tvlCap(), 42e6);
    }

    /* DEFAULTS AND ISOLATION */

    function test_uncappedMarket_BehavesAsBefore() public {
        Perp openPerp = createPerp(modules);

        uint256 posId = openMaker(openPerp, maker1Params());

        deal(USDC, users.maker1, 100_000e6);
        vm.prank(users.maker1);
        openPerp.adjustMaker(makerMarginParams(posId, 100_000e6));
    }

    function test_marketIsolation_IndependentCaps() public {
        Perp perpB = createPerp(modules);
        vm.prank(users.perpOwner);
        perpB.lowerTvlCap(TVL_CAP);

        lowerCapTo(perp.accountedTvl()); // market A is full

        // market B admits deposits against its own untouched cap and counts only its own TVL
        openMaker(perpB, maker1Params());

        assertEq(perpB.tvlCap(), TVL_CAP);
        assertApproxEqAbs(perpB.accountedTvl(), MAKER_1_MARGIN, 2, "market B counts only its own custody");

        // market A remains blocked
        deal(USDC, users.taker1, 1e6);
        vm.prank(users.taker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 1e6));
    }
}
