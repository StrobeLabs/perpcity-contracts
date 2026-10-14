// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../../src/Perp.sol";
import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice Deploys a locked Perp implementation after checking its storage layout against the deployed snapshot.
/// @dev Requires --ffi and Node.js. Repoint factories and upgrade markets separately.
contract DeployPerpImplementation is PerpProxyHelpers {
    /// @notice Checks the current source layout and deploys an implementation.
    /// @return implementation The newly deployed implementation.
    function run() public broadcast returns (address implementation) {
        _checkStorageLayout();
        implementation = address(new Perp());
    }
}
