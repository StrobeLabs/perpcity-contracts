// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IProtocolFeeManager
/// @notice Configures the protocol fee cached by markets and identifies its collection authority.
interface IProtocolFeeManager {
    /// @notice Emitted when the protocol fee is set.
    /// @param protocolFee The protocol swap-fee rate, scaled by 1e6.
    event ProtocolFeeSet(uint256 protocolFee);

    /// @notice Thrown when the protocol fee is set too high.
    error ProtocolFeeTooHigh();

    /// @notice Returns the protocol owner: sets and collects the protocol fee and selects the implementation for new
    /// markets.
    ///
    /// @return The current owner.
    function owner() external view returns (address);

    /// @notice Returns whether the caller is authorized to collect protocol fees.
    /// @param caller The caller to check.
    /// @return Whether the address is the current protocol owner.
    function canCollectProtocolFees(address caller) external view returns (bool);

    /// @notice Returns the current protocol fee, scaled by 1e6.
    /// @return The swap-volume protocol fee, scaled by 1e6.
    function protocolFee() external view returns (uint256);

    /// @notice Sets the protocol fee for subsequent market synchronizations.
    /// @dev Emits {ProtocolFeeSet}. Existing markets retain their cached fee until `syncProtocolFee` is called.
    ///
    /// Requirements:
    /// - The caller must be the protocol owner.
    /// - The fee must not exceed the system-wide 1% cap.
    ///
    /// @param newProtocolFee The new swap-volume fee, scaled by 1e6.
    function setProtocolFee(uint256 newProtocolFee) external;
}
