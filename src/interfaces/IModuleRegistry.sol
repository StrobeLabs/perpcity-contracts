// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

interface IModuleRegistry {
    enum Module {
        Pricing,
        Funding,
        Fees,
        MarginRatios,
        Lockup,
        PriceImpact
    }

    event ModuleRegistered(Module moduleType, address module);

    function modules(Module moduleType, address module) external view returns (bool);

    function registerModule(Module moduleType, address module) external;
}
