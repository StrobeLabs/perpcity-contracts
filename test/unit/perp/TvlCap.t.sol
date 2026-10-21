// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

/// @dev Every fresh-USDC ingress call site checks the accounted-TVL cap; withdrawals remain available above it.
contract TvlCapTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    uint256 internal constant TVL_CAP = 150e6;

    function setUp() public override {
        super.setUp();

        vm.prank(users.perpOwner);
        perp.lowerTvlCap(TVL_CAP);

        openMaker1();
        openTaker1();
    }

    // Reverts

    function test_openMaker_Reverts_WhenCapExceeded() public {
        // headroom is TVL_CAP - ~110e6 = ~40e6; a second 100e6 maker cannot fit
        vm.prank(users.maker2);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openMaker(maker2Params());
    }

    function test_openTaker_Reverts_WhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN - 1);

        vm.prank(users.taker2);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openTaker(taker2Params());
    }

    function test_adjustMakerDeposit_Reverts_WhenCapExceeded() public {
        // use the full 40e6 headroom under the seeded cap: large enough that the admitted deposit
        // also clears the maker margin-ratio gate, so the success leg isolates the cap
        uint128 headroom = (TVL_CAP - perp.accountedTvl()).toUint128();
        uint128 over = headroom + 1;

        vm.prank(users.maker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustMaker(makerMarginParams(posIds.maker1, int128(over)));
    }

    function test_adjustTakerDeposit_Reverts_WhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + 1e6);

        vm.prank(users.taker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 2e6));
    }

    function test_backstopTaker_Reverts_WhenCapExceeded() public {
        crashTakerBelowBackstop();
        lowerCapTo(perp.accountedTvl());

        vm.prank(users.backstopper);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_WhenCapExceeded() public {
        // rallies drown the maker's short inventory; same scenario as the BackstopMaker suite
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);
        lowerCapTo(perp.accountedTvl());

        vm.prank(users.backstopper);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_donate_Reverts_WhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl() + 5e6);

        vm.startPrank(users.perpOwner);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.donate(6e6);
        vm.stopPrank();
    }

    function test_lowerTvlCap_Reverts_NotOwner() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.lowerTvlCap, (1e6)));
    }

    function test_lowerTvlCap_Reverts_AmountNotDecreased() public {
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        vm.prank(users.perpOwner);
        perp.lowerTvlCap(TVL_CAP);
    }

    function test_setTvlCap_Reverts_NotGovernor() public {
        expectRevert_NotGovernor(abi.encodeCall(Perp.setTvlCap, (200e6)));
    }

    function test_moveMakerDeposit_Reverts_WhenCapExceeded() public {
        lowerCapTo(perp.accountedTvl());
        MoveMakerParams memory params = MoveMakerParams({
            posId: posIds.maker1,
            marginDelta: 1,
            tickLower: MAKER_1_TICK_LOWER + TICK_SPACING,
            tickUpper: MAKER_1_TICK_UPPER + TICK_SPACING,
            liquidity: MAKER_1_LIQUIDITY,
            removeAmt0Min: 0,
            removeAmt1Min: 0,
            addAmt0Max: MAX_AMT0_IN,
            addAmt1Max: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        vm.prank(users.maker1);
        perp.moveMaker(params);
    }

    // Happy paths

    function test_lowerTvlCap() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetTvlCap(120e6);
        lowerCapTo(120e6);
        assertEq(perp.tvlCap(), 120e6);
    }

    function test_setTvlCap() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetTvlCap(200e6);
        vm.prank(address(marketGovernor));
        perp.setTvlCap(200e6);
        assertEq(perp.tvlCap(), 200e6);
    }

    function test_accountedTvl_DeltaEqualsDepositAcrossFeeBearingOpen() public {
        uint256 tvlBefore = perp.accountedTvl();

        openTaker2();

        assertEq(perp.accountedTvl() - tvlBefore, TAKER_2_MARGIN, "ingress moves TVL by exactly the deposit");
    }

    function test_openTaker_ExactlyAtCapSucceeds() public {
        lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN);

        openTaker2();

        assertEq(perp.accountedTvl(), perp.tvlCap(), "market filled exactly to the cap");
    }

    function test_egress_UnaffectedAtCap() public {
        lowerCapTo(perp.accountedTvl() - 1); // cap is already exceeded

        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        adjustTakerMargin(-1e6);
        assertEq(USDC.balanceOf(users.taker1), balanceBefore + 1e6, "withdrawal unaffected at the cap");
    }

    function test_createPerp_StartsUncapped() public {
        Perp seeded = createPerp(modules);
        assertEq(seeded.tvlCap(), type(uint256).max);
    }

    // Helpers

    function lowerCapTo(uint256 newCap) internal {
        vm.prank(users.perpOwner);
        perp.lowerTvlCap(newCap);
    }

    function adjustTakerMargin(int128 marginDelta) internal {
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, marginDelta));
    }

    /// @dev Crashes the index and settles funding until the taker is below its backstop margin ratio.
    function crashTakerBelowBackstop() internal {
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);
    }
}
