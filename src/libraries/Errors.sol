// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

error Abdicated();
error ZeroDelta();
error ZeroAddress();
error ZeroAmount();
error MinAmtUnmet();
error MarginTooLow();
error MarginTooHigh();
error ZeroCapacity();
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
error DataNotTimelocked();
error HealthNotImproved();
error MarginRatioTooLow();
error DataAlreadyPending();
error PriceImpactTooHigh();
error AggregateSwapFeesTooHigh();
error TimelockNotExpired();
error UnauthorizedCaller();
error DonationsRestricted();
error PositionDoesNotExist();
error LongUtilizationExceeded();
error ShortUtilizationExceeded();
error InsufficientLiquidityToFill();

/* WITHDRAWAL CONTROLLER */

error NotPerp();
error NotGuardian();
error ClaimNotReady();
error ClaimIsPaused();
error ClaimNotPaused();
error ClaimNotPending();
error ReleasesArePaused();
error WindowNotIncreased();
error AmountNotDecreased();
error AlreadyInitialized();
error ZeroWindow();
error NotAContract();
error NotGovernor();
error TvlCapExceeded();
