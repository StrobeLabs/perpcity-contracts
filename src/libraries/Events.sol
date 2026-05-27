// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Structs.sol";

/* MAKER */

event MakerOpened(uint256 posId);
event MakerAdjusted(uint256 posId, int256 funding, uint256 longUtilFees, uint256 shortUtilFees, uint256 lpFees);
event MakerConverted(
    uint256 posId,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees,
    uint256 liqFee,
    bool isLiquidation
);
event MakerClosed(
    uint256 posId,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees,
    uint256 liqFee,
    bool isLiquidation
);
event MakerLiquidated(
    uint256 indexed posId,
    address indexed liquidator,
    address indexed liquidationFeeRecipient,
    uint128 liquidityAmount,
    uint256 liqFee,
    bool isFull,
    bool convertedToTaker
);
event MakerBackstopped(
    uint256 posId,
    uint128 marginIn,
    address posRecipient,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);

/* TAKER */

event TakerOpened(uint256 posId, SwapResult sr);
event TakerAdjusted(uint256 posId, SwapResult sr, int256 funding, uint256 utilFees);
event TakerClosed(uint256 posId, SwapResult sr, int256 funding, uint256 utilFees, uint256 liqFee, bool isLiquidation);
event TakerLiquidated(
    uint256 indexed posId,
    address indexed liquidator,
    address indexed liquidationFeeRecipient,
    uint128 perpAmount,
    uint256 liqFee,
    bool isFull
);
event TakerBackstopped(uint256 posId, uint128 marginIn, address posRecipient, int256 funding, uint256 utilFees);

/* OTHER */

event SetName(string name);
event TickDeleted(int24 tick);
event SetSymbol(string symbol);
event SetTokenURI(string tokenUri);
event CapacityUpdated(Capacity cap);
event SetTimelock(uint256 timelock);
event Abdicate(bytes4 indexed selector);
event SetBeacon(address indexed beacon);
event SetFeesModule(address indexed fees);
event OpenInterestUpdated(OpenInterest oi);
event CumulativesAccrued(Cumulatives cumls);
event ProtocolFeeSynced(uint256 protocolFee);
event SetFundingModule(address indexed funding);
event SetPricingModule(address indexed pricing);
event Accept(bytes4 indexed selector, bytes data);
event SetPriceImpactModule(address indexed priceImpact);
event RatesAndEmasRefreshed(Rates rates, PricePair emas);
event SetMarginRatiosModule(address indexed marginRatios);
event CreatorFeesCollected(uint256 amount, address recipient);
event ProtocolFeesCollected(uint256 amount, address recipient);
event MarginTransferred(int128 marginDelta, uint128 totalMargin);
event Submit(bytes4 indexed selector, bytes data, uint256 executableAt);
event Revoke(address indexed caller, bytes4 indexed selector, bytes data);
event TicksCrossed(int24 startingTick, int24 endingTick, bool zeroForOne);
event Donated(address donor, uint128 amount, uint128 badDebt, uint80 insurance);
event BadDebtAccounted(uint256 badDebt, uint256 insuranceAfter, uint128 badDebtAfter);
event LossSocialized(uint256 originalAmount, uint256 feeCharged, uint128 badDebtAfter);
event TickInitialized(int24 tick, int256 cumlFundingOppX96, int256 cumlFundingDivSqrtPOppX96);
