// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../src/Perp.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";

/// @notice CREATE2-deploys a checked Perp implementation and schedules an independent market upgrade.
/// @dev Phase 1: `forge script script/UpgradeDeterministicPerpProxy.s.sol --ffi
/// --sig "deployAndSchedule(address,bytes32,bytes)" <proxy> <salt> <data> --rpc-url <chain>`.
/// Phase 2: `forge script script/UpgradeDeterministicPerpProxy.s.sol
/// --sig "run(address,address,bytes)" <proxy> <implementation> <data> --rpc-url <chain>`.
/// Add --broadcast --verify after simulation. Choose a unique salt per version; predictions include linked-library addresses.
contract UpgradeDeterministicPerpProxy is PerpProxyHelpers {
    /// @notice Checks storage compatibility, deploys or reuses a deterministic implementation, and schedules the upgrade.
    /// @param proxy The market proxy to upgrade.
    /// @param salt The CREATE2 salt for this implementation version.
    /// @param data Optional atomic migration calldata.
    /// @return implementation The implementation address to use when executing the scheduled upgrade.
    function deployAndSchedule(address proxy, bytes32 salt, bytes calldata data)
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
        _schedule(proxy, implementation, data);
        vm.stopBroadcast();
    }

    /// @notice Executes a matured upgrade; repeated execution is a no-op once its submitted operation is consumed.
    /// @param proxy The market proxy to upgrade.
    /// @param implementation The deterministic implementation deployed and checked when scheduling.
    /// @param data The exact migration calldata submitted when scheduling.
    function run(address proxy, address implementation, bytes calldata data) public {
        require(proxy.code.length != 0 && implementation.code.length != 0, "proxy or implementation not deployed");
        bytes memory operation = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (implementation, data));
        if (_implementation(proxy) != implementation || Perp(proxy).executableAt(operation) != 0) {
            vm.startBroadcast();
            Perp(proxy).upgradeToAndCall(implementation, data);
            vm.stopBroadcast();
        }
        require(_implementation(proxy) == implementation, "unexpected implementation");
    }
}
