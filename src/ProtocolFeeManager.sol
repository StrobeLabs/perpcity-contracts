// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";

import { IProtocolFeeManager } from "./interfaces/IProtocolFeeManager.sol";
import { MAX_PROTOCOL_FEE } from "./libraries/Constants.sol";

/// @title ProtocolFeeManager
/// @notice See the documentation in {IProtocolFeeManager}.
contract ProtocolFeeManager is IProtocolFeeManager, Ownable {
    /// @inheritdoc IProtocolFeeManager
    uint256 public override protocolFee;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Initializes the protocol owner and emits the initial zero protocol fee.
    /// @param initialOwner The initial protocol owner.
    constructor(address initialOwner) {
        _initializeOwner(initialOwner);
        emit ProtocolFeeSet(0);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    PROTOCOL FEE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IProtocolFeeManager
    function owner() public view override(IProtocolFeeManager, Ownable) returns (address) {
        return super.owner();
    }

    /// @inheritdoc IProtocolFeeManager
    function canCollectProtocolFees(address caller) external view override returns (bool) {
        return caller == owner();
    }

    /// @inheritdoc IProtocolFeeManager
    function setProtocolFee(uint256 newProtocolFee) external override onlyOwner {
        require(newProtocolFee <= MAX_PROTOCOL_FEE, ProtocolFeeTooHigh());
        protocolFee = newProtocolFee;
        emit ProtocolFeeSet(newProtocolFee);
    }
}
