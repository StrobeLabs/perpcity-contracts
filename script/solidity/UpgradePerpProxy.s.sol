// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice Upgrades markets, as their owner, to a Perp implementation. Immediate; no timelock.
/// @dev Check the target implementation's source and storage compatibility before running. The source layout
/// checker does not certify arbitrary deployed bytecode. Repoint the factory separately with SetPerpImplementation.
contract UpgradePerpProxy is PerpProxyHelpers {
    /// @notice Upgrades the markets to an already deployed implementation.
    /// @param proxies The markets to upgrade; the broadcaster must own each one.
    /// @param implementation The implementation to upgrade to.
    /// @param data Optional migration calldata run atomically in each upgrade.
    function run(address[] calldata proxies, address implementation, bytes calldata data) public broadcast {
        require(proxies.length != 0, "no proxies");
        for (uint256 i; i < proxies.length; ++i) {
            _upgrade(proxies[i], implementation, data);
        }
    }
}
