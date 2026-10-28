// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev The functions `PerpV2` adds to `Perp`. `PerpV2` compiles via IR, so legacy-compiled tests call it through
/// this interface.
interface IPerpV2 {
    /// @dev The appended storage field `initializeV2` sets.
    function migrationValue() external view returns (uint256);

    /// @notice Sets the appended field; runs once, as the owner's atomic upgrade call.
    function initializeV2(uint256 value) external;
}
