// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { POOL_MANAGER } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";

import { Base } from "../../Base.sol";

contract UnlockCallbackGuardsTest is Base {
    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.prank(users.attacker);
        vm.expectRevert(Errors.NotPoolManager.selector);
        perp.unlockCallback("");
    }

    function test_unlockCallback_Reverts_InvalidCallbackAction() public {
        // any action other than MODIFY_LIQUIDITY (0) or SWAP (1) must revert.
        vm.prank(address(POOL_MANAGER));
        vm.expectRevert(Errors.InvalidCallbackAction.selector);
        perp.unlockCallback(abi.encode(uint8(2), ""));
    }
}
