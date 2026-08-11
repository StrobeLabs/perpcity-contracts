// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IPerp
/// @notice The Perp surface consumed cross-contract: the market's roles, resolved live by its
/// withdrawal controller.
interface IPerp {
    /// @notice The market owner - the withdrawal controller's guardian and the recipient of reduced claims.
    function owner() external view returns (address);

    /// @notice The market's delayed authority: loosens withdrawal protections and rotates the controller.
    function governor() external view returns (address);
}
