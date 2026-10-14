// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {WithdrawalConfig} from "../libraries/Structs.sol";

/// @title IWithdrawalController
/// @notice Per-market escrow and rate limiter that every external USDC payout routes through.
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
        uint256 indexed claimId, uint128 oldAmount, uint128 newAmount, bytes32 evidenceHash, address guardian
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
        address indexed perp, uint128 capacity, uint128 refillPerSecond, uint48 challengeWindow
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
    /// @dev Only the bound Perp may call. On the queued path the Perp must transfer `amount` USDC to this
    /// controller in the same transaction. Emits {InstantPayout} or {ClaimCreated}.
    ///
    /// Notes:
    /// - Capacity refills before the decision. A queued payout consumes no instant capacity and must be funded by
    /// the market in the same transaction.
    ///
    /// Requirements:
    /// - The caller must be the bound Perp, and the recipient must be nonzero.
    ///
    /// @param recipient The payout recipient (immutable if a claim is created).
    /// @param amount The full payout amount.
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

    /// @notice Extends the challenge window; applies immediately to every pending, unreleased claim. Guardian only.
    /// @dev Emits {ChallengeWindowSet}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - The window must strictly increase.
    ///
    /// @param newWindow The new challenge window in seconds.
    function increaseChallengeWindow(uint48 newWindow) external;

    /// @notice Tightens the bucket: neither value may increase, and availability is clamped to the new capacity.
    /// Guardian only, immediate. Passing (0, 0) atomically disables the instant path, so new payouts queue; matured
    /// escrow claims are unaffected, use pauseReleases to block those.
    /// @dev Emits {RateLimitSet}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - Neither capacity nor refill rate may increase.
    ///
    /// @param newCapacity The new instant-payout capacity in USDC decimals.
    /// @param newRefillPerSecond The new capacity restored per second, in USDC decimals.
    function lowerRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external;

    /// @notice Pauses a specific pending claim. Guardian only, immediate.
    /// @dev Emits {ClaimPaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - The claim must be pending.
    ///
    /// @param claimId The escrowed claim ID.
    function pauseClaim(uint256 claimId) external;

    /// @notice Blocks all claim releases and forces every new payout to queue. Guardian only, immediate.
    /// @dev Emits {ReleasesPaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    function pauseReleases() external;

    /// @notice Reduces (possibly to zero) a paused pending claim. Guardian only, immediate. The removed amount is
    /// sent to the current market owner - this controller's guardian - who is expected to route it to affected
    /// users or an incident distributor; the claim's recipient cannot change.
    /// @dev Emits {ClaimReduced}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current owner (guardian).
    /// - The claim must be pending.
    /// - The claim must be paused and the amount must strictly decrease; zero cancels it.
    ///
    /// @param claimId The claim to reduce.
    /// @param newAmount The new releasable amount; must be strictly lower than the current one.
    /// @param evidenceHash Hash of the off-chain evidence justifying the reduction.
    function reduceClaim(uint256 claimId, uint128 newAmount, bytes32 evidenceHash) external;

    /*//////////////////////////////////////////////////////////////////////////
                                      GOVERNOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sets the challenge window; reductions only happen through this governor path. Zero is
    /// unrepresentable - it would make the escrow a same-transaction pass-through.
    /// @dev Emits {ChallengeWindowSet}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    /// - The challenge window must be nonzero.
    ///
    /// @param newWindow The new challenge window in seconds.
    function setChallengeWindow(uint48 newWindow) external;

    /// @notice Sets bucket capacity and refill rate, clamping availability to the new capacity. Governor only.
    /// @dev Emits {RateLimitSet}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    ///
    /// @param newCapacity The new instant-payout capacity in USDC decimals.
    /// @param newRefillPerSecond The new capacity restored per second, in USDC decimals.
    function setRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external;

    /// @notice Unpauses a specific pending claim. Governor only.
    /// @dev Emits {ClaimUnpaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    /// - The claim must be pending.
    ///
    /// @param claimId The escrowed claim ID.
    function unpauseClaim(uint256 claimId) external;

    /// @notice Unblocks claim releases. Governor only.
    /// @dev Emits {ReleasesUnpaused}.
    ///
    /// Requirements:
    /// - The caller must be the bound market's current governor.
    function unpauseReleases() external;
}
