// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IFees } from "src/interfaces/modules/IFees.sol";
import { E6, Q96 } from "src/libraries/Constants.sol";
import { PricePair } from "src/libraries/Structs.sol";

/// @dev Quotes creator fees from the pool price, insurance fees from the index, and LP fees from the EMAs.
contract SnapshotFees is IFees {
    function fees(
        uint128,
        PricePair calldata spots,
        PricePair calldata emas
    )
        external
        pure
        returns (uint24, uint24, uint24)
    {
        return (_rate(spots.ammPrice), _rate(spots.index), _rate((uint256(emas.ammPrice) + emas.index) / 2));
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return 300_000;
    }

    function utilFees(uint256, uint256) external pure returns (uint64, uint64) {
        return (0, 0);
    }

    function _rate(uint256 price) private pure returns (uint24) {
        uint256 rate = price * 1000 / Q96;
        return uint24(rate > 100_000 ? 100_000 : rate);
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

    function fees(
        uint128,
        PricePair calldata,
        PricePair calldata
    )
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

/// @dev Returns the utilization buckets PerpLogic passes in as the cached rates, so tests can read them directly.
/// Swap and liquidation fees are zero.
contract UtilizationProbeFees is IFees {
    function fees(uint128, PricePair calldata, PricePair calldata) external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return 0;
    }

    function utilFees(uint256 longUtilization, uint256 shortUtilization) external pure returns (uint64, uint64) {
        return (uint64(longUtilization), uint64(shortUtilization));
    }
}

contract AccrualFees is IFees {
    uint64 public longRate;
    uint64 public shortRate;

    /// @dev Sets the next utilization rates without replacing the module.
    function setRates(uint64 long_, uint64 short_) external {
        longRate = long_;
        shortRate = short_;
    }

    /// @dev No swap fees in the accrual fixture.
    function fees(uint128, PricePair memory, PricePair memory) external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    /// @dev No keeper reward in the accrual fixture.
    function liqFee() external pure returns (uint24) {
        return 0;
    }

    /// @dev No swap fee budget.
    function maxSwapFee() external pure returns (uint256) {
        return 0;
    }

    /// @dev Returns the configured rates independently of utilization.
    function utilFees(uint256, uint256) external view returns (uint64, uint64) {
        return (longRate, shortRate);
    }
}

/// @dev Charges lower non-LP fees once the active liquidity exceeds `liquidityThreshold`.
contract LiquidityBasedNonLpFees is IFees {
    uint128 internal immutable liquidityThreshold;

    constructor(uint128 liquidityThreshold_) {
        liquidityThreshold = liquidityThreshold_;
    }

    function fees(
        uint128 liquidity,
        PricePair memory,
        PricePair memory
    )
        external
        view
        returns (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
    {
        if (liquidity > liquidityThreshold) return (1000, 2000, 0);
        return (3000, 4000, 0);
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return 7000;
    }

    function utilFees(uint256, uint256) external pure returns (uint64, uint64) {
        return (0, 0);
    }
}

/// @dev Charges no fees above `liquidityThreshold` and a 100% LP fee at or below it, beyond what `maxSwapFee` allows.
contract UnsafeDownstreamFees is IFees {
    uint128 internal immutable liquidityThreshold;

    constructor(uint128 liquidityThreshold_) {
        liquidityThreshold = liquidityThreshold_;
    }

    function fees(
        uint128 liquidity,
        PricePair memory,
        PricePair memory
    )
        external
        view
        returns (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
    {
        if (liquidity > liquidityThreshold) return (0, 0, 0);
        return (1, 0, uint24(E6));
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return E6 + 1;
    }

    function utilFees(uint256, uint256) external pure returns (uint64, uint64) {
        return (0, 0);
    }
}
