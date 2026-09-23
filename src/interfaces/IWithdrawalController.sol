// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {WithdrawalConfig} from "../libraries/Structs.sol";

/// @title IWithdrawalController
/// @notice Per-market escrow and rate limiter that every external USDC payout routes through.
interface IWithdrawalController {
    /*//////////////////////////////////////////////////////////////////////////
                                      EVENTS
    //////////////////////////////////////////////////////////////////////////*/

    event ChallengeWindowSet(uint48 challengeWindow);

    event ClaimCreated(uint256 indexed claimId, address indexed recipient, uint128 amount);

    event ClaimPaused(uint256 indexed claimId);

    event ClaimReduced(
        uint256 indexed claimId, uint128 oldAmount, uint128 newAmount, bytes32 evidenceHash, address guardian
    );

    event ClaimReleased(uint256 indexed claimId, address indexed recipient, uint128 amount);

    event ClaimUnpaused(uint256 indexed claimId);

    event ControllerInitialized(
        address indexed perp, uint128 capacity, uint128 refillPerSecond, uint48 challengeWindow
    );

    event InstantPayout(address indexed recipient, uint128 amount, uint128 availableAfter);

    event RateLimitSet(uint128 capacity, uint128 refillPerSecond);

    event ReleasesPaused();

    event ReleasesUnpaused();

    /*//////////////////////////////////////////////////////////////////////////
                                    INITIALIZER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Binds the controller to its market and seeds configuration. One-shot.
    /// @param perp The Perp this controller is permanently bound to; its owner is the guardian.
    /// @param config The market's instant-withdrawal bucket and challenge window. There are no factory
    /// defaults; a zero challenge window is rejected, and a zero bucket queues every payout.
    function initialize(address perp, WithdrawalConfig memory config) external;

    /*//////////////////////////////////////////////////////////////////////////
                                    PERP-FACING
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Requests an external payout. Instant when the full amount fits available capacity and releases
    /// are not paused; otherwise records an escrowed claim for the full amount.
    /// @dev Only the bound Perp may call. On the queued path the Perp must transfer `amount` USDC to this
    /// controller in the same transaction.
    /// @param recipient The payout recipient (immutable if a claim is created).
    /// @param amount The full payout amount.
    /// @return instant True when the payout may be wired directly; false when it was escrowed as a claim.
    function requestPayout(address recipient, uint128 amount) external returns (bool instant);

    /*//////////////////////////////////////////////////////////////////////////
                                      RELEASE
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Releases a matured, unpaused claim in full. Permissionless.
    /// @param claimId The claim to release.
    function release(uint256 claimId) external;

    /*//////////////////////////////////////////////////////////////////////////
                                      GUARDIAN
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Extends the challenge window; applies immediately to every pending, unreleased claim.
    /// Guardian only.
    function increaseChallengeWindow(uint48 newWindow) external;

    /// @notice Tightens the bucket: neither value may increase, and availability is clamped to the new
    /// capacity. Guardian only, immediate. Passing (0, 0) atomically disables the instant path, so new
    /// payouts queue; matured escrow claims are unaffected, use pauseReleases to block those.
    function lowerRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external;

    /// @notice Pauses a specific pending claim. Guardian only, immediate.
    function pauseClaim(uint256 claimId) external;

    /// @notice Blocks all claim releases and forces every new payout to queue. Guardian only, immediate.
    function pauseReleases() external;

    /// @notice Reduces (possibly to zero) a paused pending claim. Guardian only, immediate. The removed
    /// amount is sent to the current market owner - this controller's guardian - who is expected to route it
    /// to affected users or an incident distributor; the claim's recipient cannot change.
    /// @param claimId The claim to reduce.
    /// @param newAmount The new releasable amount; must be strictly lower than the current one.
    /// @param evidenceHash Hash of the off-chain evidence justifying the reduction.
    function reduceClaim(uint256 claimId, uint128 newAmount, bytes32 evidenceHash) external;

    /*//////////////////////////////////////////////////////////////////////////
                                      GOVERNOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sets the challenge window; reductions only happen through this governor path. Zero is
    /// unrepresentable - it would make the escrow a same-transaction pass-through.
    function setChallengeWindow(uint48 newWindow) external;

    /// @notice Sets bucket capacity and refill rate, clamping availability to the new capacity. Governor
    /// only.
    function setRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external;

    /// @notice Unpauses a specific pending claim. Governor only.
    function unpauseClaim(uint256 claimId) external;

    /// @notice Unblocks claim releases. Governor only.
    function unpauseReleases() external;
}
