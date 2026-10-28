// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IMarginRatios } from "src/interfaces/modules/IMarginRatios.sol";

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
