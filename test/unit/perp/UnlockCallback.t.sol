// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {Perp} from "../../../src/Perp.sol";
import {POOL_MANAGER} from "../../../src/libraries/Constants.sol";

contract UnlockCallbackTest is Base {
    function test_unlockCallback_reverts_NotPoolManager() public {
        Perp perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        vm.expectRevert(NotPoolManager.selector);
        perp.unlockCallback("");
    }

    function test_unlockCallback_reverts_InvalidCallbackAction() public {
        Perp perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        // any action other than MODIFY_LIQUIDITY (0) or SWAP (1) must revert.
        vm.prank(address(POOL_MANAGER));
        vm.expectRevert(InvalidCallbackAction.selector);
        perp.unlockCallback(abi.encode(uint8(2), ""));
    }
}
