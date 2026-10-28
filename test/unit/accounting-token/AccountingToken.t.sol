// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import { Errors } from "src/libraries/Errors.sol";

import { Base } from "../../Base.sol";

contract AccountingTokenTest is Base {
    AccountingToken internal currency0;
    AccountingToken internal currency1;

    function setUp() public override {
        super.setUp();

        currency0 = AccountingToken(Currency.unwrap(perp.currency0()));
        currency1 = AccountingToken(Currency.unwrap(perp.currency1()));
        vm.label(address(currency0), "currency0");
        vm.label(address(currency1), "currency1");
    }

    // Reverts

    function test_initialize_Reverts_AlreadyInitialized() public {
        vm.expectRevert(Errors.AlreadyInitialized.selector);
        vm.prank(users.attacker);
        currency0.initialize(address(0));

        vm.expectRevert(Errors.AlreadyInitialized.selector);
        vm.prank(users.attacker);
        currency1.initialize(address(0));
    }

    function test_transfer_Reverts_TransferNotAllowed() public {
        deal(address(currency0), users.attacker, 1);
        deal(address(currency1), users.attacker, 1);

        vm.expectRevert(AccountingToken.TransferNotAllowed.selector);
        vm.prank(users.attacker);
        currency0.transfer(users.taker1, 1);

        vm.expectRevert(AccountingToken.TransferNotAllowed.selector);
        vm.prank(users.attacker);
        currency1.transfer(users.taker1, 1);
    }

    // Happy paths

    function test_metadata_InitializedClones() public view {
        AccountingToken[2] memory tokens = [currency0, currency1];
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(tokens[i].name(), "Perp City Accounting Token");
            assertEq(tokens[i].symbol(), "PCAT");
            assertEq(tokens[i].decimals(), 6);
        }
    }
}
