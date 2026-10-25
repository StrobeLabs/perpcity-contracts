// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {TICK_SPACING, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {MoveMakerParams} from "src/libraries/Structs.sol";
import {Perp} from "src/Perp.sol";

import {Base} from "../../Base.sol";

/// @dev Every fresh-USDC ingress call site checks the accounted-TVL cap; withdrawals remain available above it.
contract TvlCapTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;

    uint256 internal constant TVL_CAP = 150e6;

    function setUp() public override {
        super.setUp();

        vm.prank(users.perpOwner);
        perp.lowerTvlCap(TVL_CAP);

        openMaker1();
        openTaker1();
    }

    // Reverts

    function test_openMaker_Reverts_TvlCapExceeded() public {
        // headroom is TVL_CAP - ~110e6 = ~40e6; a second 100e6 maker cannot fit
        vm.prank(users.maker2);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openMaker(maker2Params());
    }

    function test_openTaker_Reverts_TvlCapExceeded() public {
        _lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN - 1);

        vm.prank(users.taker2);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.openTaker(taker2Params());
    }

    function test_adjustMaker_Reverts_TvlCapExceeded() public {
        // deposit one unit more than the ~40e6 headroom under the seeded cap
        uint128 headroom = (TVL_CAP - perp.accountedTvl()).toUint128();
        uint128 over = headroom + 1;

        vm.prank(users.maker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustMaker(makerMarginParams(posIds.maker1, int128(over)));
    }

    function test_adjustTaker_Reverts_TvlCapExceeded() public {
        _lowerCapTo(perp.accountedTvl() + 1e6);

        vm.prank(users.taker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 2e6));
    }

    function test_backstopTaker_Reverts_TvlCapExceeded() public {
        // crash the index and settle funding until the taker is below its backstop margin ratio
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
        _lowerCapTo(perp.accountedTvl());

        vm.prank(users.backstopper);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_TvlCapExceeded() public {
        // rallies drown the maker's short inventory; same scenario as the BackstopMaker suite
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);
        _lowerCapTo(perp.accountedTvl());

        vm.prank(users.backstopper);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_donate_Reverts_TvlCapExceeded() public {
        _lowerCapTo(perp.accountedTvl() + 5e6);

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

    function test_moveMaker_Reverts_TvlCapExceeded() public {
        _lowerCapTo(perp.accountedTvl());
        MoveMakerParams memory params = moveMakerParams(
            posIds.maker1, MAKER_1_TICK_LOWER + TICK_SPACING, MAKER_1_TICK_UPPER + TICK_SPACING, MAKER_1_LIQUIDITY, 1
        );
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        vm.prank(users.maker1);
        perp.moveMaker(params);
    }

    // Happy paths

    function test_lowerTvlCap() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetTvlCap(120e6);
        _lowerCapTo(120e6);
        assertEq(perp.tvlCap(), 120e6);
    }

    function test_setTvlCap() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetTvlCap(200e6);
        vm.prank(address(governor));
        perp.setTvlCap(200e6);
        assertEq(perp.tvlCap(), 200e6);
    }

    function test_openTaker_FeeBearingOpenMovesAccountedTvlByDeposit() public {
        uint256 tvlBefore = perp.accountedTvl();

        openTaker2();

        assertEq(perp.accountedTvl() - tvlBefore, TAKER_2_MARGIN, "ingress moves TVL by exactly the deposit");
    }

    function test_openTaker_ExactlyAtCapSucceeds() public {
        _lowerCapTo(perp.accountedTvl() + TAKER_2_MARGIN);

        openTaker2();

        assertEq(perp.accountedTvl(), perp.tvlCap(), "market filled exactly to the cap");
    }

    function test_lowerTvlCap_BelowExistingTvlRejectsIngressAndAllowsExit() public {
        _lowerCapTo(perp.accountedTvl() / 2);
        _assertIngressBlockedAndExitAvailable();
    }

    function test_setTvlCap_BelowExistingTvlRejectsIngressAndAllowsExit() public {
        uint256 newCap = perp.accountedTvl() / 2;
        vm.prank(address(governor));
        perp.setTvlCap(newCap);
        _assertIngressBlockedAndExitAvailable();
    }

    function test_createPerp_StartsUncapped() public {
        Perp newPerp = createPerp(modules);
        assertEq(newPerp.tvlCap(), type(uint256).max);
    }

    // Helpers

    function _assertIngressBlockedAndExitAvailable() internal {
        uint256 tvlBefore = perp.accountedTvl();
        uint256 custodyBefore = USDC.balanceOf(address(perp));
        uint256 walletBefore = USDC.balanceOf(users.taker1);
        bytes memory stateBefore = abi.encode(
            perp.positions(posIds.taker1), perp.solvencyState(), perp.feeFund(), perp.cumulatives(), perp.rates()
        );
        assertGt(tvlBefore, perp.tvlCap());

        vm.prank(users.taker1);
        vm.expectRevert(Errors.TvlCapExceeded.selector);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 1));
        assertEq(
            abi.encode(
                perp.positions(posIds.taker1), perp.solvencyState(), perp.feeFund(), perp.cumulatives(), perp.rates()
            ),
            stateBefore,
            "rejected ingress preserves the books"
        );
        assertEq(USDC.balanceOf(address(perp)), custodyBefore);
        assertEq(USDC.balanceOf(users.taker1), walletBefore);

        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, -1e6));
        assertEq(USDC.balanceOf(users.taker1), walletBefore + 1e6);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore - 1e6);
        assertEq(perp.accountedTvl(), tvlBefore - 1e6);
        assertGt(perp.accountedTvl(), perp.tvlCap(), "exit succeeds while still above the cap");
    }

    function _lowerCapTo(uint256 newCap) internal {
        vm.prank(users.perpOwner);
        perp.lowerTvlCap(newCap);
    }
}
