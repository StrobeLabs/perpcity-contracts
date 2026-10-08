// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpFactory} from "../src/PerpFactory.sol";
import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice Sets the Perp implementation new markets are created with. Deployed markets are unaffected.
/// @dev The broadcaster must own the ProtocolFeeManager. `deployAndSet` deploys the implementation first; `run`
/// uses an existing one, such as the one UpgradePerpProxy just deployed.
///
/// forge script script/SetPerpImplementation.s.sol --sig "deployAndSet(address)" <factory> --rpc-url <chain>
/// forge script script/SetPerpImplementation.s.sol --sig "run(address,address)" <factory> <implementation>
///   --rpc-url <chain>
/// Simulate first; add --broadcast --verify to send.
contract SetPerpImplementation is PerpProxyHelpers {
    /// @notice Deploys an implementation and makes it the factory's default.
    /// @param factory The PerpFactory to repoint.
    /// @return implementation The newly deployed implementation.
    function deployAndSet(address factory) public returns (address implementation) {
        vm.startBroadcast();
        implementation = _deployImplementation();
        _set(factory, implementation);
        vm.stopBroadcast();
    }

    /// @notice Makes an already deployed implementation the factory's default.
    /// @param factory The PerpFactory to repoint.
    /// @param implementation The implementation for markets created from now on.
    function run(address factory, address implementation) public {
        vm.startBroadcast();
        _set(factory, implementation);
        vm.stopBroadcast();
    }

    function _set(address factory, address implementation) internal {
        PerpFactory(factory).setPerpImplementation(implementation);
        require(PerpFactory(factory).perpImplementation() == implementation, "unexpected implementation");
    }
}
