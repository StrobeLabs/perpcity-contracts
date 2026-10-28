// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { ClaimStatus, WithdrawalConfig } from "../libraries/Structs.sol";

/// @title IWithdrawalController
/// @notice Defines per-market escrow and rate limits for USDC payouts when routing is enabled.
/// @dev Each controller is permanently bound to one market, with independent funds, claims, and capacity.
/// Queuing a payout completes the position action while delaying USDC release. Roles resolve live from the market:
/// its owner can restrict releases immediately; its governor can loosen protections. Delays require an external
/// timelock governor. Rotating or disabling the controller bypasses its protections for future payouts.
///
/// Monitor {InstantPayout} and {ClaimCreated} off-chain and pause on abnormal flow. The instant-outflow bound
/// before a guardian responds is `capacity + refillPerSecond * responseTime`; matured claims bypass that bucket.
interface IWithdrawalController {
    /*//////////////////////////////////////////////////////////////////////////
                                       EVENTS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Emitted when the challenge window applied to pending claims changes.
    /// @param challengeWindow The claim delay in seconds.
    event ChallengeWindowSet(uint48 challengeWindow);

    /// @notice Emitted when the full payout amount is queued as an escrowed claim.
    /// @param claimId The escrowed claim ID.
    /// @param recipient The USDC recipient.
    /// @param amount The amount in USDC decimals.
    event ClaimCreated(uint256 indexed claimId, address indexed recipient, uint128 amount);

    /// @notice Emitted when the guardian pauses a pending claim.
    /// @param claimId The escrowed claim ID.
    event ClaimPaused(uint256 indexed claimId);

    /// @notice Emitted when a paused claim is reduced and the removed amount is paid to the guardian.
    /// @param claimId The escrowed claim ID.
    /// @param oldAmount The claim amount before reduction, in USDC decimals.
    /// @param newAmount The releasable claim amount after reduction, in USDC decimals.
    /// @param evidenceHash The hash of off-chain evidence supporting the reduction.
    /// @param guardian The market owner that reduced the claim and received the removed USDC.
    event ClaimReduced(
        uint256 indexed claimId,
        uint128 oldAmount,
        uint128 newAmount,
        bytes32 evidenceHash,
        address guardian
    );

    /// @notice Emitted when a matured, unpaused claim is paid in full.
    /// @param claimId The escrowed claim ID.
    /// @param recipient The USDC recipient.
    /// @param amount The amount in USDC decimals.
    event ClaimReleased(uint256 indexed claimId, address indexed recipient, uint128 amount);

    /// @notice Emitted when the governor unpauses a pending claim.
    /// @param claimId The escrowed claim ID.
    event ClaimUnpaused(uint256 indexed claimId);

    /// @notice Emitted when a controller is permanently bound to a market.
    /// @param perp The market permanently bound to this controller.
    /// @param capacity The maximum instant-payout capacity in USDC decimals.
    /// @param refillPerSecond The capacity restored per second, in USDC decimals.
    /// @param challengeWindow The claim delay in seconds.
    event ControllerInitialized(
        address indexed perp,
        uint128 capacity,
        uint128 refillPerSecond,
        uint48 challengeWindow
    );

    /// @notice Emitted when a payout consumes available instant capacity.
    /// @param recipient The USDC recipient.
    /// @param amount The amount in USDC decimals.
    /// @param availableAfter The remaining instant-payout capacity in USDC decimals.
    event InstantPayout(address indexed recipient, uint128 amount, uint128 availableAfter);

    /// @notice Emitted when token-bucket capacity and refill rate are set.
    /// @param capacity The maximum instant-payout capacity in USDC decimals.
    /// @param refillPerSecond The capacity restored per second, in USDC decimals.
    event RateLimitSet(uint128 capacity, uint128 refillPerSecond);

    /// @notice Emitted when the guardian blocks claim releases and forces new payouts to queue.
    event ReleasesPaused();

    /// @notice Emitted when the governor permits releases and instant payouts again.
    event ReleasesUnpaused();

    /*//////////////////////////////////////////////////////////////////////////
                                 CONTROLLER STATE VIEW
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Returns the challenge window applied to every pending claim; readiness derives from it live.
    /// @return The claim delay in seconds.
    function challengeWindow() external view returns (uint48);

    /// @notice Returns an escrowed claim. Ids are monotonically increasing and never reused.
    /// @param claimId The escrowed claim ID.
    /// @return originalAmount The amount queued, in USDC decimals.
    /// @return currentAmount The amount still claimable after reductions, in USDC decimals.
    /// @return recipient The USDC recipient.
    /// @return createdAt The time the claim was queued.
    /// @return status The claim's lifecycle status.
    /// @return paused Whether the guardian paused the claim.
    function claims(uint256 claimId)
        external
        view
        returns (
            uint128 originalAmount,
            uint128 currentAmount,
            address recipient,
            uint48 createdAt,
            ClaimStatus status,
            bool paused
        );

    /// @notice Returns the next claim ID to be assigned.
    /// @return The next claim ID.
    function nextClaimId() external view returns (uint256);

    /// @notice Returns the Perp this controller is permanently bound to; its owner is the guardian.
    /// @return The bound Perp.
    function perp() external view returns (address);

    /// @notice Returns the market's instant-payout token bucket.
    /// @return capacity The maximum instant-payout capacity in USDC decimals.
    /// @return available The instant-payout capacity currently available, in USDC decimals.
    /// @return refillPerSecond The capacity restored per second, in USDC decimals.
    /// @return lastUpdated The time the bucket was last refilled.
    function rateLimit()
        external
        view
        returns (uint128 capacity, uint128 available, uint128 refillPerSecond, uint48 lastUpdated);

    /// @notice Returns whether instant payouts queue and claim releases are blocked.
    /// @return Whether releases are paused.
    function releasesPaused() external view returns (bool);

    /// @notice Returns the total USDC reserved for pending claims; the controller's balance must always cover it.
    /// @return The reserved amount in USDC decimals.
    function totalReserved() external view returns (uint256);

    /*//////////////////////////////////////////////////////////////////////////
                                    INITIALIZER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Binds the controller to its market and seeds configuration. One-shot.
    /// @dev Emits {ControllerInitialized}.
    ///
    /// Requirements:
    /// - Initialization must not have occurred; the Perp address and challenge window must be nonzero.
    ///
    /// @param perp The Perp this controller is permanently bound to; its owner is the guardian.
    /// @param config The market's instant-withdrawal bucket and challenge window. There are no factory defaults; a
    /// zero challenge window is rejected, and a zero bucket queues every payout.
    function initialize(address perp, WithdrawalConfig memory config) external;

    /*//////////////////////////////////////////////////////////////////////////
                                    PERP-FACING
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Requests an external payout. Instant when the full amount fits available capacity and releases are
    /// not paused; otherwise records an escrowed claim for the full amount.
    /// @dev Emits {InstantPayout} or {ClaimCreated}.
    ///
    /// Notes:
    /// - Capacity refills before the decision. A queued payout consumes no instant capacity and must be funded by
    /// the market in the same transaction.
    ///
    /// Requirements:
    /// - The caller must be the bound Perp, and the recipient must be nonzero.
    ///
    /// @param recipient The payout recipient (immutable if a claim is created).
    /// @param amount The full payout amount in USDC decimals.
    /// @return instant True when the payout may be wired directly; false when it was escrowed as a claim.
    function requestPayout(address recipient, uint128 amount) external returns (bool instant);

    /*//////////////////////////////////////////////////////////////////////////
                                      RELEASE
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Releases a matured, unpaused claim in full. Permissionless.
    /// @dev Emits {ClaimReleased}.
    ///
    /// Requirements:
    /// - The claim must be pending and neither the claim nor all releases may be paused.
    /// - The claim creation timestamp plus the current challenge window must have elapsed.
    ///
    /// @param claimId The claim to release.
    function release(uint256 claimId) external;

    /*//////////////////////////////////////////////////////////////////////////
                                      GUARDIAN
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Extends the challenge window immediately for every pending claim.
    /// @dev Emits {ChallengeWindowSet}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - The window must strictly increase.
    ///
    /// @param newWindow The new challenge window in seconds.
    function increaseChallengeWindow(uint48 newWindow) external;

    /// @notice Tightens the instant-payout bucket and clamps availability to the new capacity.
    /// @dev Emits {RateLimitSet}. Passing (0, 0) queues new payouts without pausing matured claims.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - Neither capacity nor refill rate may increase.
    ///
    /// @param newCapacity The new instant-payout capacity in USDC decimals.
    /// @param newRefillPerSecond The new capacity restored per second, in USDC decimals.
    function lowerRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external;

    /// @notice Pauses a specific pending claim immediately.
    /// @dev Emits {ClaimPaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - The claim must be pending.
    ///
    /// @param claimId The escrowed claim ID.
    function pauseClaim(uint256 claimId) external;

    /// @notice Blocks all claim releases and forces new payouts to queue immediately.
    /// @dev Emits {ReleasesPaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    function pauseReleases() external;

    /// @notice Reduces a paused pending claim and sends the removed USDC to the guardian for redistribution.
    /// @dev Emits {ClaimReduced}. The claim recipient cannot change.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - The claim must be pending.
    /// - The claim must be paused and the amount must strictly decrease; zero cancels it.
    ///
    /// @param claimId The claim to reduce.
    /// @param newAmount The new releasable amount in USDC decimals; must be strictly lower than the current one.
    /// @param evidenceHash Hash of the off-chain evidence justifying the reduction.
    function reduceClaim(uint256 claimId, uint128 newAmount, bytes32 evidenceHash) external;

    /*//////////////////////////////////////////////////////////////////////////
                                      GOVERNOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sets the challenge window applied to every pending claim.
    /// @dev Emits {ChallengeWindowSet}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    /// - The challenge window must be nonzero.
    ///
    /// @param newWindow The new challenge window in seconds.
    function setChallengeWindow(uint48 newWindow) external;

    /// @notice Sets bucket capacity and refill rate, clamping availability to the new capacity.
    /// @dev Emits {RateLimitSet}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    ///
    /// @param newCapacity The new instant-payout capacity in USDC decimals.
    /// @param newRefillPerSecond The new capacity restored per second, in USDC decimals.
    function setRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external;

    /// @notice Unpauses a specific pending claim.
    /// @dev Emits {ClaimUnpaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    /// - The claim must be pending.
    ///
    /// @param claimId The escrowed claim ID.
    function unpauseClaim(uint256 claimId) external;

    /// @notice Unblocks claim releases and permits instant payouts again.
    /// @dev Emits {ReleasesUnpaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    function unpauseReleases() external;
}
