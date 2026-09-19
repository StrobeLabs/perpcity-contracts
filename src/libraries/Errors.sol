// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/*//////////////////////////////////////////////////////////////////////////
                                    PERP
//////////////////////////////////////////////////////////////////////////*/

error Abdicated();
error BeaconIndexUnreadable();
error DeadlineExpired();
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
error MaxTotalFeeExceeded();
error NegativeEquity();
error NegativeMargin();
error NotPoolManager();
error PriceOutsideRange();
error InvalidCallbackAction();
error NotLiquidatable();
error NonMakerPosition();
error NonTakerPosition();
error TicksOutOfBounds();
error HealthNotImproved();
error MarginRatioTooLow();
error PriceImpactTooHigh();
error AggregateSwapFeesTooHigh();
error UnauthorizedCaller();
error DonationsRestricted();
error PositionDoesNotExist();
error LongCloseCapacityExceeded();
error ShortCloseCapacityExceeded();
error InsufficientLiquidityToFill();
error ReduceOnlyViolated();
error StaleBeaconIndex();
error EmaWindowTooLow();

/*//////////////////////////////////////////////////////////////////////////
                           WITHDRAWAL CONTROLLER
//////////////////////////////////////////////////////////////////////////*/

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
error NotGovernor();
error TvlCapExceeded();
