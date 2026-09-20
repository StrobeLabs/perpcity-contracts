// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";
import {IFunding} from "../../src/interfaces/modules/IFunding.sol";
import {IPricing} from "../../src/interfaces/modules/IPricing.sol";
import {PricePair} from "../../src/libraries/Structs.sol";
import {MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96} from "../../src/libraries/Constants.sol";

contract UtilizationBandMock is IPriceImpact {
    uint256 public lower = MIN_SQRT_PRICE_X96;
    uint256 public upper = MAX_SQRT_PRICE_X96;

    function set(uint256 lower_, uint256 upper_) external {
        lower = lower_;
        upper = upper_;
    }

    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256) external view returns (uint256, uint256) {
        return (lower, upper);
    }
}

contract UtilizationZeroFunding is IFunding {
    function funding(PricePair memory, PricePair memory, uint256) external pure returns (int88) {
        return 0;
    }
}

contract UtilizationIndexPricing is IPricing {
    function fairPrice(uint256, uint256 index, uint256, uint256) external pure returns (uint256) {
        return index;
    }
}
