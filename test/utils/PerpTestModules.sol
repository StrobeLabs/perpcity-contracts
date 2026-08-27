// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";
import {IFees} from "../../src/interfaces/modules/IFees.sol";
import {PricePair} from "../../src/libraries/Structs.sol";

contract FlatMarginRatios is IMarginRatios {
    uint24 internal immutable _makerInit;
    uint24 internal immutable _makerLiq;
    uint24 internal immutable _makerBackstop;
    uint24 internal immutable _takerInit;
    uint24 internal immutable _takerLiq;
    uint24 internal immutable _takerBackstop;

    constructor(
        uint24 makerInit_,
        uint24 makerLiq_,
        uint24 makerBackstop_,
        uint24 takerInit_,
        uint24 takerLiq_,
        uint24 takerBackstop_
    ) {
        _makerInit = makerInit_;
        _makerLiq = makerLiq_;
        _makerBackstop = makerBackstop_;
        _takerInit = takerInit_;
        _takerLiq = takerLiq_;
        _takerBackstop = takerBackstop_;
    }

    function makerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop) {
        return (_makerInit, _makerLiq, _makerBackstop);
    }

    function takerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop) {
        return (_takerInit, _takerLiq, _takerBackstop);
    }
}

contract WidePriceImpact is IPriceImpact {
    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (0, type(uint160).max);
    }
}

/// @dev Rejects any swap that lowers the price. Core relaxes the excluded side out to the pre-swap price, so no
/// module can reject both directions.
contract RejectingPriceImpact is IPriceImpact {
    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (type(uint160).max, type(uint160).max);
    }
}

contract FlatFees is IFees {
    uint24 internal immutable _creatorFee;
    uint24 internal immutable _insuranceFee;
    uint24 internal immutable _lpFee;
    uint64 internal immutable _longUtilFee;
    uint64 internal immutable _shortUtilFee;
    uint24 internal immutable _liqFee;

    constructor(
        uint24 creatorFee_,
        uint24 insuranceFee_,
        uint24 lpFee_,
        uint64 longUtilFee_,
        uint64 shortUtilFee_,
        uint24 liqFee_
    ) {
        _creatorFee = creatorFee_;
        _insuranceFee = insuranceFee_;
        _lpFee = lpFee_;
        _longUtilFee = longUtilFee_;
        _shortUtilFee = shortUtilFee_;
        _liqFee = liqFee_;
    }

    function fees(uint128, PricePair memory, PricePair memory)
        external
        view
        returns (uint24 cFee, uint24 insFee, uint24 lpFee)
    {
        return (_creatorFee, _insuranceFee, _lpFee);
    }

    function utilFees(uint256, uint256) external view returns (uint64 longFee, uint64 shortFee) {
        return (_longUtilFee, _shortUtilFee);
    }

    function liqFee() external view returns (uint24 fee) {
        return _liqFee;
    }
}
