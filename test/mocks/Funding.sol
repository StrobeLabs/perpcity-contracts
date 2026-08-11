// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFunding} from "../../src/interfaces/modules/IFunding.sol";
import {PricePair} from "../../src/libraries/Structs.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {WAD, INT_Q96, MAX_FUNDING_PER_DAY} from "../../src/libraries/Constants.sol";

/// @title Funding
/// @notice A basic implementation of a funding module.
contract Funding is IFunding {
    using SafeCastLib for *;

    /// @inheritdoc IFunding
    function funding(PricePair memory, PricePair memory emas) external pure returns (int88) {
        int256 rate = (emas.ammPrice.toInt256() - emas.index.toInt256()) * WAD.toInt256() / INT_Q96;
        // Honor the IFunding contract: the absolute funding rate must be <= 1e18 (100%) per day.
        if (rate > MAX_FUNDING_PER_DAY) rate = MAX_FUNDING_PER_DAY;
        else if (rate < -MAX_FUNDING_PER_DAY) rate = -MAX_FUNDING_PER_DAY;
        return rate.toInt88();
    }
}
