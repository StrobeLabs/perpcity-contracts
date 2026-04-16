// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFunding} from "../interfaces/modules/IFunding.sol";
import {PricePair} from "../libraries/SharedStructs.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {INT_WAD, INT_Q96} from "../libraries/Constants.sol";

/// @title Funding
/// @notice A basic implementation of a funding module.
contract Funding is IFunding {
    using SafeCastLib for *;

    /// @inheritdoc IFunding
    function funding(PricePair memory, PricePair memory emas) external pure returns (int88) {
        return ((uint256(emas.ammPrice).toInt256() - uint256(emas.index).toInt256()) * INT_WAD / INT_Q96).toInt88();
    }
}
