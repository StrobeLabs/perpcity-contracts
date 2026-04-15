// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "../../libraries/SharedStructs.sol";

/// @title IFunding
/// @notice Interface that a funding module must implement.
interface IFunding {
    /// @notice Returns the funding paid per day per unit of position size in USD.
    /// @return funding The funding paid.
    function funding(PricePair memory spots, PricePair memory emas)
        external
        view
        returns (int88);
}
