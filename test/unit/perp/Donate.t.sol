// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

contract DonateTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    Perp public perp;
    uint256 public taker1PosId;
    uint256 public insuranceFundBalanceBefore;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        insuranceFundBalanceBefore = perp.feeFund().insurance;
    }

    function test_donate() public {
        deal(USDC, DONOR, DONATION_AMOUNT);
        vm.startPrank(DONOR);
        USDC.safeApprove(address(perp), DONATION_AMOUNT);
        perp.donate(DONATION_AMOUNT);
        vm.stopPrank();

        uint128 insuranceFundBalanceAfter = perp.feeFund().insurance;
        assertEq(insuranceFundBalanceAfter, insuranceFundBalanceBefore + DONATION_AMOUNT);
    }

    function test_donate_WhileBadDebt() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        // Funding capped at 1e18/day (Mechanism Z): accrue past insolvency at the in-spec rate so the
        // taker liquidation books bad debt (which the subsequent donation then repays).
        skip(20 days);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        perp.liquidateTaker(
            taker1PosId, BACKSTOP_RECIPIENT, int256(position(perp, taker1PosId).delta.amount0()).abs().toUint128()
        );
        vm.stopPrank();

        uint128 badDebtBefore = perp.solvencyState().badDebt;

        deal(USDC, DONOR, DONATION_AMOUNT);
        vm.startPrank(DONOR);
        USDC.safeApprove(address(perp), DONATION_AMOUNT);
        perp.donate(DONATION_AMOUNT);

        uint128 badDebtAfter = perp.solvencyState().badDebt;
        assertLt(badDebtAfter, badDebtBefore);
    }
}
