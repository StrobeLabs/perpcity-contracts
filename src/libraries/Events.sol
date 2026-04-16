// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

event MakerClosed();
event MakerOpened();
event TakerClosed();
event TakerOpened();
event MakerAdjusted();
event TakerAdjusted();
event MakerLiquidated();
event TakerLiquidated();
event MakerBackstopped();
event TakerBackstopped();
event MakerConvertedToTaker();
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
