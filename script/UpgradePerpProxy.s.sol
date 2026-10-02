// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../src/Perp.sol";
import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice Deploys a checked UUPS implementation and upgrades a market immediately as its owner.
/// @dev Run `forge script script/UpgradePerpProxy.s.sol --ffi --sig "deployAndUpgrade(address,bytes)" <proxy> <data>
/// --rpc-url <chain>`. For an implementation already deployed and checked, use --sig "run(address,address,bytes)"
/// <proxy> <implementation> <data>. Simulate before adding --broadcast --verify. Both methods must be sent by the owner.
/// deployAndUpgrade sends separate implementation-deployment and upgrade transactions. The upgrade and optional
/// migration are atomic; a failed upgrade leaves the newly deployed implementation available for a retry.
/// No upgrade submission or delay is required. Legacy directly deployed Perp contracts cannot be upgraded in place.
contract UpgradePerpProxy is PerpProxyHelpers {
    /// @notice Checks storage compatibility, deploys the implementation, and immediately upgrades the market.
    /// @param proxy The market proxy to upgrade.
    /// @param data Optional migration calldata to execute atomically with the upgrade.
    /// @return implementation The newly deployed implementation address.
    function deployAndUpgrade(address proxy, bytes calldata data) public returns (address implementation) {
        _checkStorageLayout();
        vm.startBroadcast();
        implementation = address(new Perp());
        _upgrade(proxy, implementation, data);
        vm.stopBroadcast();
    }

    /// @notice Immediately upgrades a market to an implementation already deployed and checked.
    /// @param proxy The market proxy to upgrade.
    /// @param implementation The implementation deployed and checked for this upgrade.
    /// @param data Optional migration calldata to execute atomically with the upgrade.
    function run(address proxy, address implementation, bytes calldata data) public {
        vm.startBroadcast();
        _upgrade(proxy, implementation, data);
        vm.stopBroadcast();
    }
}
