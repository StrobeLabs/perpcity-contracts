// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "./IPerp.sol";

/// @title IPerpFactory
/// @notice Interface for the PerpFactory contract.
interface IPerpFactory {
    enum Module {
        Pricing,
        Funding,
        Fees,
        MarginRatios,
        Lockup,
        PriceImpact
    }

    event ModuleRegistered(Module moduleType, address module);
    event PerpCreated(IPerp perp);
    event ProtocolFeeSet(uint256 protocolFee);

    error BeaconNotRegistered();
    error ModuleNotRegistered();
    error ProtocolFeeTooHigh();
    error NotPoolManager();
    error StartingPriceTooLow();
    error StartingPriceTooHigh();
    error EmaWindowTooLow();

    function protocolFee() external view returns (uint256);
}
