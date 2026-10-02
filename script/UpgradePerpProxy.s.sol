// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../src/Perp.sol";
import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice Deploys and schedules a UUPS upgrade, then executes it in a separate run after the market's timelock.
/// @dev Phase 1: `forge script script/UpgradePerpProxy.s.sol --ffi --sig "deployAndSchedule(address,bytes)" <proxy> <data>`.
/// Phase 2: `forge script script/UpgradePerpProxy.s.sol --sig "run(address,address,bytes)" <proxy> <implementation> <data>`.
/// Use --rpc-url <chain> for both; simulate before adding --broadcast --verify. Phase 1 must be sent by the owner.
/// Use the exact same implementation and migration calldata in phase 2. Migration access controls may require the owner.
/// This creates a new implementation for proxies deployed by this branch; it cannot upgrade legacy direct Perp contracts.
contract UpgradePerpProxy is PerpProxyHelpers {
    /// @notice Checks storage compatibility, deploys the implementation, and submits the exact upgrade calldata.
    /// @param proxy The market proxy to upgrade.
    /// @param data Optional migration calldata to execute atomically with the upgrade.
    /// @return implementation The new implementation address to use when executing the scheduled upgrade.
    function deployAndSchedule(address proxy, bytes calldata data) public returns (address implementation) {
        _checkStorageLayout();
        vm.startBroadcast();
        implementation = address(new Perp());
        _schedule(proxy, implementation, data);
        vm.stopBroadcast();
    }

    /// @notice Executes an already submitted upgrade once its timelock expires.
    /// @param proxy The market proxy to upgrade.
    /// @param implementation The implementation deployed and checked when scheduling.
    /// @param data The exact migration calldata submitted when scheduling.
    function run(address proxy, address implementation, bytes calldata data) public {
        vm.startBroadcast();
        Perp(proxy).upgradeToAndCall(implementation, data);
        vm.stopBroadcast();
        require(_implementation(proxy) == implementation, "unexpected implementation");
    }
}
