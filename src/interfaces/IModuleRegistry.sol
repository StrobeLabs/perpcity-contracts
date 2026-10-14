// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IModuleRegistry
/// @notice Maintains an informational module allowlist that does not gate market creation.
interface IModuleRegistry {
    /// @notice The module category used by the informational registry.
    /// @custom:value0 Pricing Mark-price configuration.
    /// @custom:value1 Funding Daily funding configuration.
    /// @custom:value2 Fees Swap, liquidation, and utilization fee configuration.
    /// @custom:value3 MarginRatios Live risk thresholds.
    /// @custom:value4 PriceImpact Swap-execution price bounds.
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

    /// @notice Emitted when a module's approval is revoked.
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    event ModuleUnregistered(Module moduleType, address module);

    /// @notice Returns whether a module is registered.
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    /// @return Whether the module is currently registered in this category.
    function modules(Module moduleType, address module) external view returns (bool);

    /// @notice Registers a module as recommended configuration.
    /// @dev Emits {ModuleRegistered}.
    ///
    /// Requirements:
    /// - The caller must be the registry owner.
    ///
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    function registerModule(Module moduleType, address module) external;

    /// @notice Removes a module from the recommendation list without affecting existing markets.
    /// @dev Emits {ModuleUnregistered}.
    ///
    /// Requirements:
    /// - The caller must be the registry owner.
    ///
    /// @param moduleType The type of module.
    /// @param module The address of the module.
    function unregisterModule(Module moduleType, address module) external;
}
