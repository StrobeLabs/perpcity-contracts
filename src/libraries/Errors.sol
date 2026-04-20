// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

error ZeroDelta();
error MinAmtUnmet();
error MarginTooLow();
error NoSystemFunds();
error ZeroLiquidity();
error MaxAmtExceeded();
error NegativeEquity();
error NegativeMargin();
error NotPoolManager();
error NotLiquidatable();
error NonMakerPosition();
error NonTakerPosition();
error TicksOutOfBounds();
error MarginRatioTooLow();
error PriceImpactTooHigh();
error UnauthorizedCaller();
error PositionValueTooLow();
error PositionDoesNotExist();
error LongUtilizationExceeded();
error ShortUtilizationExceeded();
error InsufficientLiquidityToFill();
error DataAlreadyPending();
error DataNotTimelocked();
error TimelockNotExpired();
error Abdicated();
