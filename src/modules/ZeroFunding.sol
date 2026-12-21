// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IFunding } from "../interfaces/modules/IFunding.sol";
import { PricePair } from "../libraries/Structs.sol";

/// @title ZeroFunding
/// @notice Funding module for retiring a v1 market: the daily funding rate is always zero.
/// @dev A wind-down tool, not a pricing model. With funding at zero the mark is no longer tethered to the index,
/// so point a market here only when its remaining job is to let holders exit. The fees module is untouched, so
/// utilization (borrow) fees keep accruing and still push idle positions out. The market's governor installs it
/// with `setFundingModule`; v1 applies the change and refreshes the cached rate in the same call.
contract ZeroFunding is IFunding {
    /// @inheritdoc IFunding
    function funding(PricePair calldata, PricePair calldata, uint256) external pure override returns (int88) {
        return 0;
    }
}
