// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";
import {IFees} from "../../src/interfaces/modules/IFees.sol";
import {PricePair} from "../../src/libraries/Structs.sol";
import {E6, WAD} from "../../src/libraries/Constants.sol";

contract FlatMarginRatios is IMarginRatios {
    /// @inheritdoc IMarginRatios
    uint24 public immutable makerInitRatio;
    /// @inheritdoc IMarginRatios
    uint24 public immutable makerLiqRatio;
    /// @inheritdoc IMarginRatios
    uint24 public immutable makerBackstopRatio;
    /// @inheritdoc IMarginRatios
    uint24 public immutable takerInitRatio;
    /// @inheritdoc IMarginRatios
    uint24 public immutable takerLiqRatio;
    /// @inheritdoc IMarginRatios
    uint24 public immutable takerBackstopRatio;

    constructor(
        uint24 makerInit_,
        uint24 makerLiq_,
        uint24 makerBackstop_,
        uint24 takerInit_,
        uint24 takerLiq_,
        uint24 takerBackstop_
    ) {
        makerInitRatio = makerInit_;
        makerLiqRatio = makerLiq_;
        makerBackstopRatio = makerBackstop_;
        takerInitRatio = takerInit_;
        takerLiqRatio = takerLiq_;
        takerBackstopRatio = takerBackstop_;
    }

    /// @inheritdoc IMarginRatios
    function makerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop) {
        return (makerInitRatio, makerLiqRatio, makerBackstopRatio);
    }

    /// @inheritdoc IMarginRatios
    function takerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop) {
        return (takerInitRatio, takerLiqRatio, takerBackstopRatio);
    }
}

contract WidePriceImpact is IPriceImpact {
    /// @inheritdoc IPriceImpact
    uint256 public constant MAX_PRICE_IMPACT_BOUND = WAD;
    /// @inheritdoc IPriceImpact
    /// @dev Effectively unbounded: any amm movement is accepted.
    uint256 public constant priceImpactBound = WAD;

    /// @inheritdoc IPriceImpact
    function sqrtPriceBounds(uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (0, type(uint160).max);
    }
}

contract RejectingPriceImpact is IPriceImpact {
    /// @inheritdoc IPriceImpact
    uint256 public constant MAX_PRICE_IMPACT_BOUND = WAD;
    /// @inheritdoc IPriceImpact
    /// @dev Zero: this double rejects every swap.
    uint256 public constant priceImpactBound = 0;

    /// @inheritdoc IPriceImpact
    function sqrtPriceBounds(uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (type(uint160).max, type(uint160).max);
    }
}

contract FlatFees is IFees {
    /// @inheritdoc IFees
    uint24 public immutable cFee;
    /// @inheritdoc IFees
    uint24 public immutable insFee;
    /// @inheritdoc IFees
    uint24 public immutable liqFee;

    /// @inheritdoc IFees
    /// @dev Unused: this double charges flat utilization fees rather than evaluating a curve.
    uint256 public constant targetUtilization = 0;
    /// @inheritdoc IFees
    /// @dev Unused: see targetUtilization.
    uint256 public constant slopeBeforeTarget = 0;
    /// @inheritdoc IFees
    /// @dev Unused: see targetUtilization.
    uint256 public constant slopeAfterTarget = 0;

    uint24 internal immutable _lpFee;
    uint64 internal immutable _longUtilFee;
    uint64 internal immutable _shortUtilFee;

    constructor(
        uint24 creatorFee_,
        uint24 insuranceFee_,
        uint24 lpFee_,
        uint64 longUtilFee_,
        uint64 shortUtilFee_,
        uint24 liqFee_
    ) {
        cFee = creatorFee_;
        insFee = insuranceFee_;
        _lpFee = lpFee_;
        _longUtilFee = longUtilFee_;
        _shortUtilFee = shortUtilFee_;
        liqFee = liqFee_;
    }

    /// @inheritdoc IFees
    /// @dev Solidity has no struct constants, so this stays a function. Flat LP fee: start equals target, with no
    ///      volatility scaling.
    function lpFeeConfig() external view returns (uint24, uint24, uint128, uint24, uint24) {
        return (_lpFee, _lpFee, 1, 0, E6);
    }

    /// @inheritdoc IFees
    function fees(uint128, PricePair memory, PricePair memory) external view returns (uint24, uint24, uint24) {
        return (cFee, insFee, _lpFee);
    }

    /// @inheritdoc IFees
    function utilFees(uint256, uint256) external view returns (uint64 longFee, uint64 shortFee) {
        return (_longUtilFee, _shortUtilFee);
    }
}
