// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpFactory} from "../../src/PerpFactory.sol";
import {BaseScript} from "./BaseScript.sol";

/// @notice Sets the Perp implementation new markets are created with. Deployed markets are unaffected.
/// @dev The broadcaster must own the ProtocolFeeManager.
contract SetPerpImplementation is BaseScript {
    /// @notice Makes an already deployed implementation the factory's default.
    /// @param factory The PerpFactory to repoint.
    /// @param implementation The implementation for markets created from now on.
    function run(address factory, address implementation) public broadcast {
        PerpFactory(factory).setPerpImplementation(implementation);
        require(PerpFactory(factory).perpImplementation() == implementation, "unexpected implementation");
    }
}
