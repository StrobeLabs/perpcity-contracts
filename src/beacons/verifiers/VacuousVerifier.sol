// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IVerifierWrapper} from "../../interfaces/beacons/IVerifierWrapper.sol";

/// @title VacuousVerifier
/// @notice A verifier wrapper that always returns true
contract VacuousVerifier is IVerifierWrapper {
    /// @inheritdoc IVerifierWrapper
    function verifier() external pure returns (address) {
        return address(0);
    }

    /// @inheritdoc IVerifierWrapper
    /// @dev Always returns success = true. Expects encoded public signals to be abi.encode(uint256)
    function verify(bytes calldata, bytes calldata encodedPublicSignals)
        external
        pure
        returns (bool success, uint256 data)
    {
        success = true;
        data = abi.decode(encodedPublicSignals, (uint256));
    }
}
