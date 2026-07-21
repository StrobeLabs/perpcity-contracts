// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IProtocolFeeManager
/// @notice Interface for the ProtocolFeeManager contract.
interface IProtocolFeeManager {
    /// @notice Emitted when the protocol fee is set.
    event ProtocolFeeSet(uint256 protocolFee);

    /// @notice Thrown when the protocol fee is set too high.
    error ProtocolFeeTooHigh();

    /// @notice Returns the current protocol fee.
    /// @dev The protocol fee is expressed in hundredths of a bip.
    /// @return protocolFee The protocol fee.
    function protocolFee() external view returns (uint256);

    /// @notice Sets the protocol fee.
    /// @dev The protocol fee is expressed in hundredths of a bip and cannot exceed the system-wide 1% cap.
    /// @param newProtocolFee The new protocol fee.
    function setProtocolFee(uint256 newProtocolFee) external;

    /// @notice Returns whether the caller is authorized to collect protocol fees.
    /// @param caller The caller to check.
    /// @return canCollect Whether the caller is authorized to collect protocol fees.
    function canCollectProtocolFees(address caller) external view returns (bool);
}
