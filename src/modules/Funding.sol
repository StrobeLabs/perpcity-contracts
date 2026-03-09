// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFunding} from "../interfaces/modules/IFunding.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @title Funding
/// @notice A basic implementation of a funding module
contract Funding is IFunding {
    using SafeCastLib for *;
    
    /// @inheritdoc IFunding
    function funding(uint256 mark, uint256 index, uint256 emaMark, uint256 emaIndex) external pure returns (int256) {
        return mark.toInt256() - index.toInt256();
    }
}