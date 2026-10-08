// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice Upgrades markets, as their owner, to a Perp implementation. Immediate; no timelock.
/// @dev `deployAndUpgrade` checks the storage layout (needs --ffi and Node.js), deploys the implementation, then
/// upgrades each market; `run` upgrades to an existing one. `data` is optional migration calldata run atomically in
/// each upgrade (0x for none). Repoint the factory separately with SetPerpImplementation.s.sol.
///
/// forge script script/UpgradePerpProxy.s.sol --ffi --sig "deployAndUpgrade(address[],bytes)" "[<proxy>,...]" <data>
///   --rpc-url <chain>
/// forge script script/UpgradePerpProxy.s.sol --sig "run(address[],address,bytes)" "[<proxy>,...]" <implementation>
///   <data> --rpc-url <chain>
/// Simulate first; add --broadcast --verify to send.
contract UpgradePerpProxy is PerpProxyHelpers {
    /// @notice Checks the storage layout, deploys the implementation, and upgrades the markets to it.
    /// @param proxies The markets to upgrade; the broadcaster must own each one.
    /// @param data Optional migration calldata run atomically in each upgrade.
    /// @return implementation The newly deployed implementation.
    function deployAndUpgrade(address[] calldata proxies, bytes calldata data) public returns (address implementation) {
        _checkStorageLayout();
        vm.startBroadcast();
        implementation = _deployImplementation();
        _upgradeAll(proxies, implementation, data);
        vm.stopBroadcast();
    }

    /// @notice Upgrades the markets to an already deployed implementation.
    /// @param proxies The markets to upgrade; the broadcaster must own each one.
    /// @param implementation The implementation to upgrade to.
    /// @param data Optional migration calldata run atomically in each upgrade.
    function run(address[] calldata proxies, address implementation, bytes calldata data) public {
        vm.startBroadcast();
        _upgradeAll(proxies, implementation, data);
        vm.stopBroadcast();
    }

    function _upgradeAll(address[] calldata proxies, address implementation, bytes memory data) internal {
        require(proxies.length != 0, "no proxies");
        for (uint256 i; i < proxies.length; ++i) {
            _upgrade(proxies[i], implementation, data);
        }
    }
}
