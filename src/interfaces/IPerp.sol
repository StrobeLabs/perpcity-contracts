// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IPerp {
    struct MakerPosition {
        address holder;
        uint128 margin;
        uint128 liquidity;
        uint160 sqrtPriceLowerX96;
        uint160 sqrtPriceUpperX96;
        uint256 perpsBorrowed;
        uint256 usdBorrowed;
        int256 entryCumulativeFunding;
        int256 entryCumulativeFundingDivBySqrtMark;
    }

    struct TakerPosition {
        address holder;
        bool isLong;
        uint128 size;
        uint256 margin;
        uint256 entryValue;
        int256 entryCumulativeFunding;
    }

    error MarginTooLow(uint256 desiredMargin, uint256 minMargin);
    error MarginTooHigh(uint256 desiredMargin, uint256 maxMargin);
    error LeverageTooLow(uint256 desiredLeverage, uint256 minOpeningLeverage);
    error LeverageTooHigh(uint256 desiredLeverage, uint256 maxOpeningLeverage);
    error InvalidClose(address caller, address positionHolder, bool isLiquidatable);

    function openMakerPosition(uint128 margin, uint128 liquidity, int24 tickLower, int24 tickUpper) external;

    function closeMakerPosition(uint256 makerPosId) external;

    function openTakerPosition(bool isLong, uint128 margin, uint128 leverage) external;

    function closeTakerPosition(uint256 takerPosId) external;
}