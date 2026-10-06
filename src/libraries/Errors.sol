// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title Errors
/// @notice Custom errors shared across the protocol.
library Errors {
    /*//////////////////////////////////////////////////////////////////////////
                                        PERP
    //////////////////////////////////////////////////////////////////////////*/

    error Abdicated();
    error AggregateSwapFeesTooHigh();
    error BeaconIndexUnreadable();
    error DeadlineExpired();
    error DonationsRestricted();
    error EmaWindowTooLow();
    error HealthNotImproved();
    error IdenticalTicks();
    error InsufficientLiquidityToFill();
    error InvalidCallbackAction();
    error LongCloseCapacityExceeded();
    error MarginRatioTooLow();
    error MarginTooHigh();
    error MarginTooLow();
    error MaxAmtExceeded();
    error MaxTotalFeeExceeded();
    error MinAmtUnmet();
    error NegativeEquity();
    error NegativeMargin();
    error NonMakerPosition();
    error NonTakerPosition();
    error NoSurplus();
    error NoSystemFunds();
    error NotLiquidatable();
    error NotPoolManager();
    error PositionDoesNotExist();
    error PriceImpactTooHigh();
    error PriceOutsideRange();
    error ReduceOnlyViolated();
    error ShortCloseCapacityExceeded();
    error StaleBeaconIndex();
    error TicksOutOfBounds();
    error UnauthorizedCaller();
    error ZeroAddress();
    error ZeroAmount();
    error ZeroCapacity();
    error ZeroDelta();
    error ZeroLiquidity();

    /*//////////////////////////////////////////////////////////////////////////
                               WITHDRAWAL CONTROLLER
    //////////////////////////////////////////////////////////////////////////*/

    error AlreadyInitialized();
    error AmountNotDecreased();
    error ClaimIsPaused();
    error ClaimNotPaused();
    error ClaimNotPending();
    error ClaimNotReady();
    error NotGovernor();
    error NotGuardian();
    error NotPerp();
    error ReleasesArePaused();
    error TvlCapExceeded();
    error WindowNotIncreased();
    error ZeroWindow();
}
