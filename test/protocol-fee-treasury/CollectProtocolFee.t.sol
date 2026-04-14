// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";

contract CollectProtocolFeeTest is Base {
    function test_canCollectProtocolFees_for_owner() public view {
        assertTrue(protocolFeeManager.canCollectProtocolFees(owner));
    }

    function test_canCollectProtocolFees_for_non_owner() public view {
        assertFalse(protocolFeeManager.canCollectProtocolFees(OPEN_TAKER_CALLER));
    }
}
