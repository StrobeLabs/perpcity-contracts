// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev Declares the functions `PerpV2` adds to `Perp`. Tests compiled without `via_ir` use this interface to call
/// the IR-compiled implementation.
interface IPerpV2 {
    /// @dev The appended storage field `initializeV2` sets.
    function migrationValue() external view returns (uint256);

    /// @notice Sets the appended field once during the owner's atomic upgrade call.
    function initializeV2(uint256 value) external;
}
