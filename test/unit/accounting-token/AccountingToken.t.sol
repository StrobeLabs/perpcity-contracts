// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {AlreadyInitialized} from "../../../src/libraries/Errors.sol";
import {AccountingToken} from "../../../src/AccountingToken.sol";
import {Perp} from "../../../src/Perp.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

contract AccountingTokenTest is Base {
    AccountingToken public currency0;
    AccountingToken public currency1;

    function setUp() public override {
        super.setUp();

        Perp perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        currency0 = AccountingToken(Currency.unwrap(perp.CURRENCY_0()));
        currency1 = AccountingToken(Currency.unwrap(perp.CURRENCY_1()));
    }

    function test_initialize_Reverts_AlreadyInitialized() public {
        vm.expectRevert(AlreadyInitialized.selector);
        currency0.initialize(address(0));

        vm.expectRevert(AlreadyInitialized.selector);
        currency1.initialize(address(0));
    }

    function test_initialize_Reverts_TransferNotAllowed() public {
        address currencyHolder = makeAddr("currencyHolder");
        address currencyReceiver = makeAddr("currencyReceiver");
        deal(address(currency0), currencyHolder, 1);
        deal(address(currency1), currencyHolder, 1);

        vm.expectRevert(AccountingToken.TransferNotAllowed.selector);
        vm.prank(currencyHolder);
        currency0.transfer(currencyReceiver, 1);

        vm.expectRevert(AccountingToken.TransferNotAllowed.selector);
        vm.prank(currencyHolder);
        currency1.transfer(currencyReceiver, 1);
    }
}
