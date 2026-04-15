// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import "../../src/libraries/Errors.sol";
import "../../src/libraries/SharedStructs.sol";
import {Perp} from "../../src/Perp.sol";

contract UnlockCallbackTest is Base {
    function test_unlockCallback_reverts_NotPoolManager() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(NotPoolManager.selector);
        perp.unlockCallback("");
    }
}
