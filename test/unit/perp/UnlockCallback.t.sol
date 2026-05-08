// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/SharedStructs.sol";
import {Perp} from "../../../src/Perp.sol";

contract UnlockCallbackTest is Base {
    function test_unlockCallback_reverts_NotPoolManager() public {
        Perp perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        vm.expectRevert(NotPoolManager.selector);
        perp.unlockCallback("");
    }
}
