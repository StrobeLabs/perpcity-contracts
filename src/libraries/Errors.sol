// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title Errors
/// @notice Custom errors shared across the protocol.
library Errors {
    /*//////////////////////////////////////////////////////////////////////////
                                        PERP
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Thrown when the called function selector has been permanently disabled.
    error Abdicated();

    /// @notice Thrown when module and cached protocol swap fees exceed 100% in aggregate.
    error AggregateSwapFeesTooHigh();

    /// @notice Thrown when the beacon call fails or its observation cannot be decoded.
    error BeaconIndexUnreadable();

    /// @notice Thrown when the block timestamp is later than the supplied deadline.
    error DeadlineExpired();

    /// @notice Thrown when a caller other than the owner donates while permissionless donations are disabled.
    error DonationsRestricted();

    /// @notice Thrown when the EMA window is zero.
    error EmaWindowTooLow();

    /// @notice Thrown when a required signed equity-to-value improvement is not satisfied.
    error HealthNotImproved();

    /// @notice Thrown when a maker move requests the same range boundaries.
    error IdenticalTicks();

    /// @notice Thrown when the swap cannot fill the requested perp amount without an allowed terminal write-off.
    error InsufficientLiquidityToFill();

    /// @notice Thrown when the unlock callback receives an unknown action code.
    error InvalidCallbackAction();

    /// @notice Thrown when long taker exposure or a sell exceeds physical long-close depth.
    error LongCloseCapacityExceeded();

    /// @notice Thrown when the action fails its applicable admission, repair, conversion, or restoration margin
    /// gate.
    error MarginRatioTooLow();

    /// @notice Thrown when a margin input exceeds the signed transfer representation.
    error MarginTooHigh();

    /// @notice Thrown when an opening or withdrawal leaves less than the required minimum margin.
    error MarginTooLow();

    /// @notice Thrown when a swap, liquidity change, or liquidation exceeds its maximum amount.
    error MaxAmtExceeded();

    /// @notice Thrown when a taker action exceeds its maximum total swap fee.
    error MaxTotalFeeExceeded();

    /// @notice Thrown when a liquidity removal or taker sell returns less than the minimum amount.
    error MinAmtUnmet();

    /// @notice Thrown when a voluntary close has negative equity.
    error NegativeEquity();

    /// @notice Thrown when settlement leaves negative margin on a path that requires nonnegative margin.
    error NegativeMargin();

    /// @notice Thrown when a maker-only action targets a position with no maker liquidity.
    error NonMakerPosition();

    /// @notice Thrown when a taker-only action targets a position with maker liquidity.
    error NonTakerPosition();

    /// @notice Thrown when the market has no USDC above its accounted liabilities.
    error NoSurplus();

    /// @notice Thrown when active collateral is zero while bad debt exists and a claim exceeds that debt.
    error NoSystemFunds();

    /// @notice Thrown when the position is not below the applicable liquidation or backstop threshold.
    error NotLiquidatable();

    /// @notice Thrown when the unlock callback caller is not the configured PoolManager.
    error NotPoolManager();

    /// @notice Thrown when no active position owner is recorded for the supplied ID.
    error PositionDoesNotExist();

    /// @notice Thrown when swap execution or a terminal short-close write-off exceeds the accepted price-impact
    /// conditions.
    error PriceImpactTooHigh();

    /// @notice Thrown when a beacon index is outside the allowed price domain.
    error PriceOutsideRange();

    /// @notice Thrown when a reduce-only adjustment increases absolute exposure or flips side.
    error ReduceOnlyViolated();

    /// @notice Thrown when short taker exposure or a buy exceeds physical short-close depth.
    error ShortCloseCapacityExceeded();

    /// @notice Thrown when a beacon observation is too old or dated after the current block.
    error StaleBeaconIndex();

    /// @notice Thrown when maker range boundaries fall outside the allowed tick domain.
    error TicksOutOfBounds();

    /// @notice Thrown when the caller does not own the position or lacks protocol-fee collection authority.
    error UnauthorizedCaller();

    /// @notice Thrown when an address required to be nonzero is zero.
    error ZeroAddress();

    /// @notice Thrown when an amount required to be nonzero is zero.
    error ZeroAmount();

    /// @notice Thrown when a liquidity addition provides less than one perp atom of closing capacity on both sides.
    error ZeroCapacity();

    /// @notice Thrown when a taker opening or liquidation requests zero perp exposure.
    error ZeroDelta();

    /// @notice Thrown when a maker opening, move, or liquidation requests zero liquidity.
    error ZeroLiquidity();

    /*//////////////////////////////////////////////////////////////////////////
                               WITHDRAWAL CONTROLLER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Thrown when an accounting token or withdrawal controller has already been initialized.
    error AlreadyInitialized();

    /// @notice Thrown when a restrictive update increases a value or fails its required decrease.
    error AmountNotDecreased();

    /// @notice Thrown when a claim release targets a paused claim.
    error ClaimIsPaused();

    /// @notice Thrown when a reduction targets an unpaused claim.
    error ClaimNotPaused();

    /// @notice Thrown when a claim action targets a nonexistent or finalized claim.
    error ClaimNotPending();

    /// @notice Thrown when the current challenge window has not elapsed.
    error ClaimNotReady();

    /// @notice Thrown when the caller is not the market's current governor.
    error NotGovernor();

    /// @notice Thrown when the caller is not the market's current owner.
    error NotGuardian();

    /// @notice Thrown when the payout requester is not the controller's bound market.
    error NotPerp();

    /// @notice Thrown when claim releases are globally paused.
    error ReleasesArePaused();

    /// @notice Thrown when fresh USDC ingress would exceed the accounted-TVL cap.
    error TvlCapExceeded();

    /// @notice Thrown when the guardian does not strictly increase the challenge window.
    error WindowNotIncreased();

    /// @notice Thrown when a controller challenge window is zero.
    error ZeroWindow();
}
