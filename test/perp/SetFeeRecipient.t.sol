// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {Perp} from "../../src/Perp.sol";

contract SetFeeRecipientTest is Base {
    function test_setFeeRecipient_success() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.prank(FEE_RECIPIENT);
        perp.setFeeRecipient(OPEN_TAKER_CALLER);

        assertEq(perp.feeRecipient(), OPEN_TAKER_CALLER);
    }

    function test_setFeeRecipient_reverts_CallerNotFeeRecipient() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.CallerNotFeeRecipient.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.setFeeRecipient(OPEN_TAKER_CALLER);
    }
}
