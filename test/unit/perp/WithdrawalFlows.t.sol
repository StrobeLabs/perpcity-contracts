// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";

import { Base } from "../../Base.sol";

contract WithdrawalControllerAccessTest is Base {
    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();
    }

    function test_setWithdrawalController_Reverts_NotGovernor() public {
        // the owner restricts, the governor rotates
        expectRevert_NotGovernor(abi.encodeCall(IPerp.setWithdrawalController, (address(1))));
    }
}
