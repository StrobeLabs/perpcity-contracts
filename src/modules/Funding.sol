// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFunding} from "../interfaces/modules/IFunding.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {INT_WAD, INT_Q96} from "../libraries/Constants.sol";

/// @title Funding
/// @notice A basic implementation of a funding module
contract Funding is IFunding {
    using SafeCastLib for *;
    
    /// @inheritdoc IFunding
    function funding(uint256, uint256, uint256 emaAmmPrice, uint256 emaIndex) external pure returns (int96) {
        return ((emaAmmPrice.toInt256() - emaIndex.toInt256()) * INT_WAD / INT_Q96).toInt96();
    }
}