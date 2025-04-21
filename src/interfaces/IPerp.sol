// SPDX-License-Identifier: MIT
pragma solidity >=0.8.25;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IBeacon } from "./IBeacon.sol";

interface IPerp {
    struct Position {
        bool isLong;
        uint256 size; // number of perp assets held, with PERP_PRECISION
        uint256 margin; // USDC put up as collateral
        uint256 entryValue; // USDC value of the position at the time of entry; used to calculate pnl
        int256 entryCumulativeFunding; // cumulativeFunding at the time of entry; used to calculate funding
        uint256 shares; // shares minted to this contract when position was opened
    }

    event MarketCreated(address beacon, uint256 indexPrice);
    event PositionOpened(
        address indexed holder,
        bool isLong,
        uint256 size,
        uint256 margin,
        uint256 entryValue,
        int256 entryCumulativeFunding,
        uint256 newMarkPrice
    );
    event PositionClosed(
        address indexed holder,
        bool isLong,
        uint256 size,
        uint256 margin,
        uint256 exitValue,
        int256 exitCumulativeFunding,
        uint256 newMarkPrice,
        bool isLiquidation
    );
    event FundingRateUpdated(int256 fundingRate);

    error PositionAlreadyExists();
    error PositionSizeTooLow();
    error MarginTooLow();
    error MarginTooHigh();
    error InsufficientBuyingPower();
    error PositionNotFound();
    error PositionLiquidatable();
    error PositionNotLiquidatable();
    error UnauthorizedClose();

    function initialize(
        IERC20 usdcToken,
        string memory vaultTokenName,
        string memory vaultTokenSymbol,
        uint256 indexPrice,
        IBeacon _beacon,
        address initialOwner
    )
        external;

    function openPosition(bool isLong, uint256 size, uint256 margin) external;
    function closePosition(address holder) external;

    function positions(address holder) external view returns (Position memory);
    function fundingRate() external view returns (int256);
    function cumulativeFunding() external view returns (int256);
    function lastFundingUpdate() external view returns (uint256);
    function beacon() external view returns (IBeacon);

    function markPrice() external view returns (uint256);

    function previewLiquidationPrice(
        bool isLong,
        uint256 size,
        uint256 margin
    )
        external
        view
        returns (int256 liquidationPrice);

    function previewLiquidationPrice(address holder) external view returns (int256 liquidationPrice);
    function previewIsLiquidatable(address holder) external view returns (bool liquidatable);

    function previewLeftoverMargin(address holder)
        external
        view
        returns (int256 leftoverMargin, int256 funding, int256 pnl, uint256 marginRatio);

    function previewChangePerpSupply(bool isRemove, uint256 amount) external view returns (uint256 usdSupplyChange);
}
