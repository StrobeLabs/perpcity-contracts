// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IMarginRatios} from "src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {IFunding} from "src/interfaces/modules/IFunding.sol";
import {Q96, WAD, ONE_DAY} from "src/libraries/Constants.sol";
import {PricePair} from "src/libraries/Structs.sol";

/// @dev Administrative test doubles use a frozen rate over each interval. Economic integration is tested against Funding.
abstract contract ConstantFundingAccrual is IFunding {
    function accruedFunding(PricePair memory spots, PricePair memory emas, uint256, uint256 dt, uint256)
        external
        view
        returns (int256)
    {
        return int256(this.funding(spots, emas, spots.index)) * int256(dt * Q96) / int256(WAD * ONE_DAY);
    }
}

/// @dev Price-independent funding rate; call Perp.touch() after setRate so the market caches it.
contract SettableFunding is ConstantFundingAccrual {
    int88 public rate;

    function setRate(int88 rate_) external {
        rate = rate_;
    }

    function funding(PricePair memory, PricePair memory, uint256) external view returns (int88) {
        return rate;
    }
}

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

/// @dev Mutable ratios with no timelock or validation, for exercising the core's live-read
/// semantics: raising a tuple mid-test instantly changes what outstanding positions are judged
/// against. Production modules must timelock updates instead (see IMarginRatios LIVE SEMANTICS).
contract SettableMarginRatios is IMarginRatios {
    uint24 internal _makerInit = 1e6;
    uint24 internal _makerLiq = 0.9e6;
    uint24 internal _makerBackstop = 0.8e6;
    uint24 internal _takerInit = 0.1e6;
    uint24 internal _takerLiq = 0.05e6;
    uint24 internal _takerBackstop = 0.02e6;

    function setMakerMarginRatios(uint24 init_, uint24 liq_, uint24 backstop_) external {
        (_makerInit, _makerLiq, _makerBackstop) = (init_, liq_, backstop_);
    }

    function setTakerMarginRatios(uint24 init_, uint24 liq_, uint24 backstop_) external {
        (_takerInit, _takerLiq, _takerBackstop) = (init_, liq_, backstop_);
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

    function fees(uint128, PricePair calldata, PricePair calldata)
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

    function maxSwapFee() external view returns (uint256 rateE6) {
        return uint256(_creatorFee) + _insuranceFee + _lpFee;
    }
}
