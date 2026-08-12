// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IModuleRegistry
/// @notice Interface for the ModuleRegistry contract.
interface IModuleRegistry {
    /// @notice The type of module.
    enum Module {
        Pricing,
        Funding,
        Fees,
        MarginRatios,
        PriceImpact
    }

    /// @notice Emitted when a module is registered.
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    event ModuleRegistered(Module moduleType, address module);

    /// @notice Emitted when a module's registration is revoked.
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    event ModuleUnregistered(Module moduleType, address module);

    /// @notice Returns whether a module is registered.
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    /// @return isRegistered Whether the module is registered.
    function modules(Module moduleType, address module) external view returns (bool);

    /// @notice Registers a module.
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    function registerModule(Module moduleType, address module) external;

    /// @notice Revokes a module's registration.
    /// @dev Approvals are no longer append-only: a module later found compromised, obsolete, or unsafe can be
    /// unregistered so integrators reading `modules()` stop treating it as approved.
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    function unregisterModule(Module moduleType, address module) external;
}
