// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Perp } from "src/Perp.sol";

/// @dev Calls fee collection again during a payout to test duplicate collection.
contract FeeCollectionController {
    Perp internal immutable market;
    bool internal immutable protocol;
    bool internal entered;

    constructor(Perp market_, bool protocol_) {
        market = market_;
        protocol = protocol_;
    }

    function collect(address recipient) external {
        _collect(recipient);
    }

    function requestPayout(address recipient, uint128) external returns (bool) {
        require(msg.sender == address(market));
        if (!entered) {
            entered = true;
            _collect(recipient);
            entered = false;
        }
        return true;
    }

    function _collect(address recipient) private {
        if (protocol) market.collectProtocolFees(recipient);
        else market.collectCreatorFees(recipient);
    }
}
