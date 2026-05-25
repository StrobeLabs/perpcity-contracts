// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFunding} from "../../src/interfaces/modules/IFunding.sol";
import {PricePair} from "../../src/libraries/SharedStructs.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {INT_WAD, INT_Q96} from "../../src/libraries/Constants.sol";

/// @title Funding
/// @notice A basic implementation of a funding module.
contract Funding is IFunding {
    using SafeCastLib for *;

    /// @inheritdoc IFunding
    function funding(PricePair memory, PricePair memory emas) external pure returns (int88) {
        return ((emas.ammPrice.toInt256() - emas.index.toInt256()) * INT_WAD / INT_Q96).toInt88();
    }
}
