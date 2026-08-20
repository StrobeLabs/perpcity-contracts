// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFunding} from "../../src/interfaces/modules/IFunding.sol";
import {PricePair} from "../../src/libraries/Structs.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {WAD, INT_Q96} from "../../src/libraries/Constants.sol";

/// @title Funding
/// @notice A basic implementation of a funding module.
contract Funding is IFunding {
    using SafeCastLib for *;

    /// @inheritdoc IFunding
    /// @dev This mock applies no cap, so the effective maximum is 100%.
    uint256 public constant maxFundingPerDayPercent = WAD;
    /// @inheritdoc IFunding
    uint256 public constant fundingRateMultiplier = WAD;

    /// @inheritdoc IFunding
    function funding(PricePair memory, PricePair memory emas, uint256) external pure returns (int88) {
        return ((emas.ammPrice.toInt256() - emas.index.toInt256()) * WAD.toInt256() / INT_Q96).toInt88();
    }
}
