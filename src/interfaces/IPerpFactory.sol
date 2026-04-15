// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IPerpFactory
/// @notice Interface for the PerpFactory contract.
interface IPerpFactory {
    event PerpCreated(address perp);

    error NotPoolManager();
    error StartingPriceTooLow();
    error StartingPriceTooHigh();
    error EmaWindowTooLow();
}
