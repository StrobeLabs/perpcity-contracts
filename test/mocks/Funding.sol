// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { IFunding } from "src/interfaces/modules/IFunding.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { PricePair } from "src/libraries/Structs.sol";

/// @dev Price-independent funding rate; call Perp.touch() after setRate so the market caches it.
contract SettableFunding is IFunding {
    int88 internal rate;

    function setRate(int88 rate_) external {
        rate = rate_;
    }

    function funding(PricePair memory, PricePair memory, uint256) external view returns (int88) {
        return rate;
    }
}

contract IndexAndEmaFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory spots, PricePair memory emas, uint256) external pure returns (int88) {
        uint256 encoded = uint256(spots.index) / Q96 * 1e12 + uint256(emas.index) / Q96;
        return encoded.toInt256().toInt88();
    }
}

contract MarkFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory, PricePair memory, uint256 markPrice) external pure returns (int88) {
        return (markPrice / Q96).toInt256().toInt88();
    }
}
