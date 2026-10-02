// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../src/Perp.sol";
import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice CREATE2-deploys or reuses a checked Perp implementation and immediately upgrades a market as its owner.
/// @dev Run `forge script script/UpgradeDeterministicPerpProxy.s.sol --ffi
/// --sig "deployAndUpgrade(address,bytes32,bytes)" <proxy> <salt> <data> --rpc-url <chain>`.
/// For an implementation already deployed and checked, use --sig "run(address,address,bytes)" <proxy> <implementation>
/// <data>. Simulate before adding --broadcast --verify. No submission or delay is required. Choose a unique salt per version;
/// predictions include linked-library addresses. Empty-data reruns are a no-op if the implementation is already active.
/// Nonempty migration calldata is always executed and must respect the migration's initialization guards.
contract UpgradeDeterministicPerpProxy is PerpProxyHelpers {
    /// @notice Checks storage compatibility, deploys or reuses a deterministic implementation, and immediately upgrades the market.
    /// @param proxy The market proxy to upgrade.
    /// @param salt The CREATE2 salt for this implementation version.
    /// @param data Optional atomic migration calldata.
    /// @return implementation The deterministic implementation address.
    function deployAndUpgrade(address proxy, bytes32 salt, bytes calldata data)
        public
        returns (address implementation)
    {
        _checkStorageLayout();
        implementation = vm.computeCreate2Address(salt, keccak256(type(Perp).creationCode), CREATE2_FACTORY);
        vm.startBroadcast();
        if (implementation.code.length == 0) {
            address deployed = address(new Perp{salt: salt}());
            require(deployed == implementation, "unexpected CREATE2 implementation");
        }
        if (_implementation(proxy) != implementation || data.length != 0) _upgrade(proxy, implementation, data);
        vm.stopBroadcast();
    }

    /// @notice Immediately upgrades a market; an empty-data rerun is a no-op if the implementation is already active.
    /// @param proxy The market proxy to upgrade.
    /// @param implementation The deterministic implementation deployed and checked for this upgrade.
    /// @param data Optional migration calldata; nonempty data is always executed.
    function run(address proxy, address implementation, bytes calldata data) public {
        require(proxy.code.length != 0 && implementation.code.length != 0, "proxy or implementation not deployed");
        if (_implementation(proxy) != implementation || data.length != 0) {
            vm.startBroadcast();
            _upgrade(proxy, implementation, data);
            vm.stopBroadcast();
        }
        require(_implementation(proxy) == implementation, "unexpected implementation");
    }
}
