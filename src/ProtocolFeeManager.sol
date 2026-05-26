// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";

/// @dev OVERVIEW
/// This contract stores the current protocol fee. Perp markets cache this value and only update it when
/// syncProtocolFee() is called on the market.

contract ProtocolFeeManager is IProtocolFeeManager, Ownable {
    uint256 public immutable MAX_PROTOCOL_FEE;

    /// @inheritdoc IProtocolFeeManager
    uint256 public protocolFee;

    constructor(address owner, uint256 maxProtocolFee) {
        _initializeOwner(owner);
        MAX_PROTOCOL_FEE = maxProtocolFee;
        emit ProtocolFeeSet(0);
    }

    /// @inheritdoc IProtocolFeeManager
    function setProtocolFee(uint256 newProtocolFee) external onlyOwner {
        require(newProtocolFee <= MAX_PROTOCOL_FEE, ProtocolFeeTooHigh());
        protocolFee = newProtocolFee;
        emit ProtocolFeeSet(newProtocolFee);
    }

    /// @inheritdoc IProtocolFeeManager
    function canCollectProtocolFees(address caller) external view returns (bool) {
        return caller == owner();
    }
}
