// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { PostconditionsBase } from "./postconditions/PostconditionsBase.sol";

abstract contract EnvironmentHandler is PostconditionsBase {
    function advanceTime(uint256 secondsRaw) public {
        uint256 dt = _bound(secondsRaw, 1, 1 days);
        hevm.warp(block.timestamp + dt);
    }

    /// @dev Signs and submits a bounded beacon move so positions can actually drift into liquidatable and
    /// backstoppable territory during a run.
    function moveIndex(uint256 indexSeed) public {
        _pushIndex(_bound(indexSeed, INITIAL_INDEX / 2, INITIAL_INDEX * 2));
    }
}
