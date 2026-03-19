// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";
import {IFees} from "../../src/interfaces/modules/IFees.sol";

contract FlatMarginRatios is IMarginRatios {
    uint24 internal immutable _makerInit;
    uint24 internal immutable _makerLiq;
    uint24 internal immutable _takerInit;
    uint24 internal immutable _takerLiq;

    constructor(uint24 makerInit_, uint24 makerLiq_, uint24 takerInit_, uint24 takerLiq_) {
        _makerInit = makerInit_;
        _makerLiq = makerLiq_;
        _takerInit = takerInit_;
        _takerLiq = takerLiq_;
    }

    function makerMarginRatios() external view returns (uint24 init, uint24 liq) {
        return (_makerInit, _makerLiq);
    }

    function takerMarginRatios() external view returns (uint24 init, uint24 liq) {
        return (_takerInit, _takerLiq);
    }
}

contract WidePriceImpact is IPriceImpact {
    function sqrtPriceBounds(uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (0, type(uint160).max);
    }
}

contract RejectingPriceImpact is IPriceImpact {
    function sqrtPriceBounds(uint256, uint256, uint256, uint256)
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
    uint96 internal immutable _utilFee;
    uint24 internal immutable _liqFee;

    constructor(uint24 creatorFee_, uint24 insuranceFee_, uint24 lpFee_, uint96 utilFee_, uint24 liqFee_) {
        _creatorFee = creatorFee_;
        _insuranceFee = insuranceFee_;
        _lpFee = lpFee_;
        _utilFee = utilFee_;
        _liqFee = liqFee_;
    }

    function fees() external view returns (uint24 cFee, uint24 insFee, uint24 lpFee) {
        return (_creatorFee, _insuranceFee, _lpFee);
    }

    function utilFee() external view returns (uint96 fee) {
        return _utilFee;
    }

    function liqFee() external view returns (uint24 fee) {
        return _liqFee;
    }
}
