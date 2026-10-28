// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { CustomRevert } from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import { POOL_MANAGER } from "src/libraries/Constants.sol";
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

    function test_transferFrom_Reverts_EvenWithAllowance() public {
        vm.prank(address(POOL_MANAGER));
        currency0.approve(users.attacker, 23);
        vm.expectRevert(AccountingToken.TransferNotAllowed.selector);
        vm.prank(users.attacker);
        currency0.transferFrom(address(POOL_MANAGER), users.taker1, 1);
    }

    function test_take_Reverts_UnderlyingTransferNotAllowed() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(currency0),
                bytes4(keccak256("transfer(address,uint256)")),
                abi.encodeWithSelector(AccountingToken.TransferNotAllowed.selector),
                abi.encodeWithSelector(CurrencyLibrary.ERC20TransferFailed.selector)
            )
        );
        POOL_MANAGER.unlock(abi.encode(address(currency0)));
    }

    /// @dev Exercises the token's transfer restriction through V4's underlying-token payout.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER));
        address token = abi.decode(data, (address));
        POOL_MANAGER.take(Currency.wrap(token), users.attacker, 1);
        return "";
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
