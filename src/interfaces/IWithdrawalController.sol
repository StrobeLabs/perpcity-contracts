// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IWithdrawalController
/// @notice Interface for the per-market WithdrawalController contract.
interface IWithdrawalController {
    /// @notice Token-bucket configuration bounding a market's instant USDC egress.
    struct ExitRateLimit {
        /// @dev Maximum accumulated instant-withdrawal capacity.
        uint128 capacity;
        /// @dev Currently available instant-withdrawal capacity; never exceeds capacity.
        uint128 available;
        /// @dev Capacity restored per second, saturating at capacity.
        uint128 refillPerSecond;
        /// @dev Timestamp of the last refill accrual.
        uint48 lastUpdated;
    }

    /// @notice Lifecycle status of an escrowed claim.
    enum ClaimStatus {
        None,
        Pending,
        Completed,
        Cancelled
    }

    /// @notice An escrowed payout awaiting its challenge window.
    struct Claim {
        /// @dev Amount escrowed at creation.
        uint128 originalAmount;
        /// @dev Releasable amount; only the guardian may decrease it.
        uint128 currentAmount;
        /// @dev Immutable payout recipient.
        address recipient;
        /// @dev Creation timestamp; readiness derives from this plus the market's current challenge window.
        uint48 createdAt;
        /// @dev Lifecycle status.
        ClaimStatus status;
        /// @dev Whether the guardian has paused this specific claim.
        bool paused;
    }

    /// @notice Binds the controller to its market and seeds configuration. One-shot.
    /// @param perp The Perp this controller is permanently bound to.
    /// @param factory The PerpFactory that resolves the protocol admin and guardian roles.
    /// @param capacity Initial bucket capacity (also the initial available amount).
    /// @param refillPerSecond Initial bucket refill rate.
    /// @param challengeWindow Initial challenge window for escrowed claims.
    /// @param timelock Initial timelock for admin loosening actions.
    function initialize(
        address perp,
        address factory,
        uint128 capacity,
        uint128 refillPerSecond,
        uint48 challengeWindow,
        uint256 timelock
    ) external;

    /// @notice Requests an external payout. Instant when the full amount fits available capacity and releases
    /// are not paused; otherwise records an escrowed claim for the full amount.
    /// @dev Only the bound Perp may call. On the queued path the Perp must transfer `amount` USDC to this
    /// controller in the same transaction.
    /// @param recipient The payout recipient (immutable if a claim is created).
    /// @param amount The full payout amount.
    /// @return instant True when the payout may be wired directly; false when it was escrowed as a claim.
    function requestPayout(address recipient, uint128 amount) external returns (bool instant);

    /// @notice Releases a matured, unpaused claim in full. Permissionless.
    /// @param claimId The claim to release.
    function release(uint256 claimId) external;
}
