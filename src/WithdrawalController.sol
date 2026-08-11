// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Events.sol";
import {USDC} from "./libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {IWithdrawalController} from "./interfaces/IWithdrawalController.sol";

/// @dev The minimal surface the controller needs from its bound Perp: the market owner (this controller's
/// guardian, and the recipient of reduced claim amounts) and the market governor (delayed authority).
interface IPerp {
    function owner() external view returns (address);
    function governor() external view returns (address);
}

/// @dev OVERVIEW
/// One WithdrawalController is deployed per market as a minimal proxy and permanently bound to its Perp. Every
/// external USDC payout from the market either passes through this controller's token bucket (instant path) or
/// becomes a fixed escrowed claim held here behind the market's challenge window (queued path). Position state
/// changes always complete in the Perp; only USDC release is limited. Markets share nothing: funds, claims,
/// capacity, pauses, and configuration are all per-controller.
///
/// The security bound is `capacity + refillPerSecond * guardianResponseTime`: that much can leave before a
/// guardian responds. Detecting abnormal flow is deliberately left off-chain (index InstantPayout and
/// ClaimCreated, alert, then pauseReleases) rather than approximated in custody code.
///
/// @dev TRUST MODEL
/// Both roles resolve live from the bound Perp, so each market is governed by whoever its creator designated.
/// The guardian is the market owner and may only restrict, immediately: pause releases, pause a claim, reduce
/// a paused claim, lower instant limits, and increase the challenge window. Every loosening action - unpausing
/// releases or a claim, raising limits, shortening the window - is callable only by the market's governor
/// (a timelock or other governance contract), so emergency shutdown is immediate while reopening is delayed.
/// A reduced claim's removed amount is sent to the current market owner, who is expected to route it to the
/// affected users or an incident distributor rather than have it socialized automatically. Claim recipients
/// can never change, and no arbitrary-call or sweep functionality exists.
contract WithdrawalController is IWithdrawalController {
    using SafeTransferLib for address;

    /// @notice The Perp this controller is permanently bound to; its owner is the guardian.
    address public perp;

    /// @notice The market's instant-payout token bucket.
    ExitRateLimit public rateLimit;
    /// @notice Challenge window applied to every pending claim; readiness derives from it live.
    uint48 public challengeWindow;
    /// @notice Blocks both instant payouts (they queue instead) and claim releases while set.
    bool public releasesPaused;

    /// @notice Escrowed claims by id. Ids are monotonically increasing and never reused.
    mapping(uint256 => Claim) public claims;
    /// @notice The next claim id to be assigned.
    uint256 public nextClaimId;
    /// @notice Total USDC reserved for pending claims; the controller's balance must always cover it.
    uint256 public totalReserved;

    modifier onlyPerp() {
        if (msg.sender != perp) revert NotPerp();
        _;
    }

    /// @dev Resolved live from the Perp, so guardianship follows market ownership transfers.
    modifier onlyGuardian() {
        if (msg.sender != IPerp(perp).owner()) revert NotGuardian();
        _;
    }

    /// @dev Resolved live from the Perp, so a governor handoff applies immediately.
    modifier onlyGovernor() {
        if (msg.sender != IPerp(perp).governor()) revert NotGovernor();
        _;
    }

    /// @inheritdoc IWithdrawalController
    function initialize(address perp_, uint128 capacity_, uint128 refillPerSecond_, uint48 challengeWindow_) external {
        if (perp != address(0)) revert AlreadyInitialized();
        if (perp_ == address(0)) revert ZeroAddress();
        if (challengeWindow_ == 0) revert ZeroWindow();
        perp = perp_;
        rateLimit = ExitRateLimit({
            capacity: capacity_,
            available: capacity_,
            refillPerSecond: refillPerSecond_,
            lastUpdated: uint48(block.timestamp)
        });
        challengeWindow = challengeWindow_;
        nextClaimId = 1;
        emit ControllerInitialized(perp_, capacity_, refillPerSecond_, challengeWindow_);
    }

    /* PERP-FACING */

    /// @inheritdoc IWithdrawalController
    function requestPayout(address recipient, uint128 amount) external onlyPerp returns (bool instant) {
        // A zero recipient reverts on transfer anyway; rejecting it here stops the queued path from minting
        // a claim that can never be released.
        if (recipient == address(0)) revert ZeroAddress();
        _refresh();
        if (!releasesPaused && amount <= rateLimit.available) {
            rateLimit.available -= amount;
            emit InstantPayout(recipient, amount, rateLimit.available);
            return true;
        }

        uint256 claimId = nextClaimId++;
        claims[claimId] = Claim({
            originalAmount: amount,
            currentAmount: amount,
            recipient: recipient,
            createdAt: uint48(block.timestamp),
            status: ClaimStatus.Pending,
            paused: false
        });
        totalReserved += amount;
        emit ClaimCreated(claimId, recipient, amount);
        return false;
    }

    /* RELEASE */

    /// @inheritdoc IWithdrawalController
    function release(uint256 claimId) external {
        Claim memory claim = claims[claimId];
        if (claim.status != ClaimStatus.Pending) revert ClaimNotPending();
        if (releasesPaused) revert ReleasesArePaused();
        if (claim.paused) revert ClaimIsPaused();
        if (!_matured(claim.createdAt)) revert ClaimNotReady();

        claims[claimId].status = ClaimStatus.Completed;
        totalReserved -= claim.currentAmount;
        USDC.safeTransfer(claim.recipient, claim.currentAmount);
        emit ClaimReleased(claimId, claim.recipient, claim.currentAmount);
    }

    /* GUARDIAN - immediate, restrict-only */

    function pauseReleases() external onlyGuardian {
        releasesPaused = true;
        emit ReleasesPaused();
    }

    function pauseClaim(uint256 claimId) external onlyGuardian {
        if (claims[claimId].status != ClaimStatus.Pending) revert ClaimNotPending();
        claims[claimId].paused = true;
        emit ClaimPaused(claimId);
    }

    /// @notice Reduces (possibly to zero) a paused pending claim. The removed amount returns to the market
    /// via the Perp's recovery hook - never to the guardian - and the recipient cannot change.
    function reduceClaim(uint256 claimId, uint128 newAmount, bytes32 evidenceHash) external onlyGuardian {
        Claim memory claim = claims[claimId];
        if (claim.status != ClaimStatus.Pending) revert ClaimNotPending();
        if (!claim.paused) revert ClaimNotPaused();
        if (newAmount >= claim.currentAmount) revert AmountNotDecreased();

        uint128 delta = claim.currentAmount - newAmount;
        claims[claimId].currentAmount = newAmount;
        if (newAmount == 0) claims[claimId].status = ClaimStatus.Cancelled;
        totalReserved -= delta;

        // The removed amount goes to the current market owner as a manual gate: an incident operator can
        // refund the specific affected users or forward to a distributor, instead of the protocol silently
        // socializing funds clawed back from what may have been a malicious claim.
        USDC.safeTransfer(IPerp(perp).owner(), delta);
        emit ClaimReduced(claimId, claim.currentAmount, newAmount, evidenceHash, msg.sender);
    }

    /// @notice Tightens the bucket: neither value may increase, and availability is clamped to the new
    /// capacity. Refreshes under the old configuration first. Passing (0, 0) atomically disables the instant
    /// path, so new payouts queue; matured escrow claims are unaffected, use pauseReleases to block those.
    function lowerRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external onlyGuardian {
        _refresh();
        ExitRateLimit memory limit = rateLimit;
        if (newCapacity > limit.capacity || newRefillPerSecond > limit.refillPerSecond) revert AmountNotDecreased();
        rateLimit.capacity = newCapacity;
        rateLimit.refillPerSecond = newRefillPerSecond;
        if (rateLimit.available > newCapacity) rateLimit.available = newCapacity;
        emit RateLimitSet(newCapacity, newRefillPerSecond);
    }

    /// @notice Extends the challenge window; applies immediately to every pending, unreleased claim.
    function increaseChallengeWindow(uint48 newWindow) external onlyGuardian {
        if (newWindow <= challengeWindow) revert WindowNotIncreased();
        challengeWindow = newWindow;
        emit ChallengeWindowSet(newWindow);
    }

    /* LOOSENING - callable only by the market governor */

    function unpauseReleases() external onlyGovernor {
        releasesPaused = false;
        emit ReleasesUnpaused();
    }

    function unpauseClaim(uint256 claimId) external onlyGovernor {
        if (claims[claimId].status != ClaimStatus.Pending) revert ClaimNotPending();
        claims[claimId].paused = false;
        emit ClaimUnpaused(claimId);
    }

    /// @notice Sets bucket capacity and refill rate. Refreshes with the old configuration first and clamps
    /// availability to the new capacity.
    function setRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external onlyGovernor {
        _refresh();
        rateLimit.capacity = newCapacity;
        rateLimit.refillPerSecond = newRefillPerSecond;
        if (rateLimit.available > newCapacity) rateLimit.available = newCapacity;
        emit RateLimitSet(newCapacity, newRefillPerSecond);
    }

    /// @notice Sets the challenge window; reductions only happen through this governor path. Zero is
    /// unrepresentable - it would make the escrow a same-transaction pass-through.
    function setChallengeWindow(uint48 newWindow) external onlyGovernor {
        if (newWindow == 0) revert ZeroWindow();
        challengeWindow = newWindow;
        emit ChallengeWindowSet(newWindow);
    }

    /* INTERNAL */

    /// @dev Claim readiness derives from the market's CURRENT window, so guardian increases apply
    /// retroactively to pending claims.
    function _matured(uint48 createdAt) private view returns (bool) {
        return block.timestamp >= uint256(createdAt) + uint256(challengeWindow);
    }

    /// @dev Accrues refill up to now, saturating at capacity. Unused refill never accumulates beyond it.
    function _refresh() internal {
        ExitRateLimit memory limit = rateLimit;
        uint256 refilled =
            uint256(limit.available) + (block.timestamp - uint256(limit.lastUpdated)) * uint256(limit.refillPerSecond);
        rateLimit.available = uint128(FixedPointMathLib.min(refilled, uint256(limit.capacity)));
        rateLimit.lastUpdated = uint48(block.timestamp);
    }
}
