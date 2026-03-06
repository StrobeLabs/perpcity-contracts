// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../base/Base.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";

contract UnlockCallbackTest is Base {
    function test_unlockCallback_reverts_NotPoolManager() public {
        vm.expectRevert(IPerpFactory.NotPoolManager.selector);
        perpFactory.unlockCallback("");
    }
}