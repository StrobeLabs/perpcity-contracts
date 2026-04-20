// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./SharedStructs.sol";

event MakerOpened(uint256 posId, address indexed holder, Position position, Maker maker);
event MakerAdjusted(
    uint256 posId,
    Position position,
    Maker maker,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);
event MakerConverted(
    uint256 posId,
    Position position,
    Maker maker,
    Taker taker,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);
event MakerClosed(
    uint256 posId,
    Position position,
    Maker maker,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);
event MakerLiquidated(uint256 posId, uint256 liqFee, address feeRecipient);
event MakerBackstopped(
    uint256 posId,
    Position position,
    Maker maker,
    uint128 marginIn,
    address posRecipient,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);

event TakerOpened(uint256 posId, address indexed holder, Position position, Taker taker, SwapResult sr);
event TakerAdjusted(uint256 posId, Position position, Taker taker, SwapResult sr, int256 funding, uint256 utilFees);
event TakerClosed(uint256 posId, Position position, Taker taker, SwapResult sr, int256 funding, uint256 utilFees);
event TakerLiquidated(uint256 posId, uint256 liqFee, address feeRecipient);
event TakerBackstopped(
    uint256 posId,
    Position position,
    Taker taker,
    uint128 marginIn,
    address posRecipient,
    int256 funding,
    uint256 utilFees
);

event CreatorFeesCollected(uint256 amount, address recipient);
event ProtocolFeesCollected(uint256 amount, address recipient);
event ProtocolFeeSynced(uint256 protocolFee);

event Donated(address donor, uint128 amount, uint128 badDebt, uint80 insurance);
event CumulativesAccrued(Cumulatives cumls);
event RatesAndEmasRefreshed(Rates rates, PricePair emas);
event OpenInterestUpdated(OpenInterest oi);
event CapacityUpdated(Capacity cap);

event MarginTransferred(int128 marginDelta, uint128 totalMargin);
event BadDebtAccounted(uint256 badDebt, uint256 insuranceAfter, uint128 badDebtAfter);
event LossSocialized(uint256 originalAmount, uint256 feeCharged, uint128 badDebtAfter);

event TickInitialized(int24 tick, TickInfo tickInfo);
event TickDeleted(int24 tick);

event Submit(bytes4 indexed selector, bytes data, uint256 executableAt);
event Revoke(address indexed caller, bytes4 indexed selector, bytes data);
event Accept(bytes4 indexed selector, bytes data);
event SetBeacon(address indexed beacon);
event SetPricingModule(address indexed pricing);
event SetFundingModule(address indexed funding);
event SetFeesModule(address indexed fees);
event SetMarginRatiosModule(address indexed marginRatios);
event SetPriceImpactModule(address indexed priceImpact);
event SetTimelock(uint256 timelock);
event Abdicate(bytes4 indexed selector);
event SetName(string name);
event SetSymbol(string symbol);
event SetTokenURI(string tokenUri);
