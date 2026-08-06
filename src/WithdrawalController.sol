// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Events.sol";
import {USDC} from "./libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {IWithdrawalController} from "./interfaces/IWithdrawalController.sol";

/// @dev Minimal surface the controller needs from its Perp: the recovery hook that re-absorbs
/// guardian-reduced claim amounts into the market's bad-debt/insurance accounting.
interface IPerpRecovery {
    function absorbRecovery(uint128 amount) external;
}

/// @dev Minimal surface the controller needs from its factory: live resolution of the protocol-level
/// controller roles, so multisig rotation is a single factory update rather than N controller updates.
interface IControllerRoles {
    function controllerAdmin() external view returns (address);
    function controllerGuardian() external view returns (address);
}

/// @dev OVERVIEW
/// One WithdrawalController is deployed per market as a minimal proxy and permanently bound to its Perp. Every
/// external USDC payout from the market either passes through this controller's token bucket (instant path) or
/// becomes a fixed escrowed claim held here behind the market's challenge window (queued path). Position state
/// changes always complete in the Perp; only USDC release is limited. Markets share nothing: funds, claims,
/// capacity, pauses, and configuration are all per-controller.
///
/// @dev TRUST MODEL
/// The guardian (protocol-level, factory-resolved) may only restrict: pause releases, pause a claim, reduce a
/// paused claim (funds return to the market via absorbRecovery, never to the guardian), lower instant limits,
/// and increase the challenge window. Loosening actions (raising limits, reducing the window, changing the
/// timelock) belong to the protocol admin behind this controller's timelock. Recipients can never change, and
/// no arbitrary-call or sweep functionality exists.
contract WithdrawalController is IWithdrawalController {
    using SafeTransferLib for address;

    /// @notice The Perp this controller is permanently bound to.
    address public perp;
    /// @notice The factory that resolves the protocol admin and guardian roles.
    address public factory;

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

    /// @dev Timelock for admin loosening actions, mirroring the Perp timelock idiom: the admin submits exact
    /// calldata, and after the delay anyone may execute it. Unlike the Perp, the timelock is seeded nonzero at
    /// initialization so loosening is never immediate on a fresh market.
    uint256 public timelock;
    mapping(bytes => uint256) public executableAt;

    modifier onlyPerp() {
        if (msg.sender != perp) revert NotPerp();
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != IControllerRoles(factory).controllerGuardian()) revert NotGuardian();
        _;
    }

    /// @inheritdoc IWithdrawalController
    function initialize(
        address perp_,
        address factory_,
        uint128 capacity_,
        uint128 refillPerSecond_,
        uint48 challengeWindow_,
        uint256 timelock_
    ) external {
        if (perp != address(0)) revert AlreadyInitialized();
        if (perp_ == address(0)) revert ZeroAddress();
        perp = perp_;
        factory = factory_;
        rateLimit = ExitRateLimit({
            capacity: capacity_,
            available: capacity_,
            refillPerSecond: refillPerSecond_,
            lastUpdated: uint48(block.timestamp)
        });
        challengeWindow = challengeWindow_;
        timelock = timelock_;
        nextClaimId = 1;
        emit ControllerInitialized(perp_, capacity_, refillPerSecond_, challengeWindow_, timelock_);
    }

    /* PERP-FACING */

    /// @inheritdoc IWithdrawalController
    function requestPayout(address recipient, uint128 amount) external onlyPerp returns (bool instant) {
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
        if (block.timestamp < uint256(claim.createdAt) + uint256(challengeWindow)) revert ClaimNotReady();

        claims[claimId].status = ClaimStatus.Completed;
        totalReserved -= claim.currentAmount;
        USDC.safeTransfer(claim.recipient, claim.currentAmount);
        emit ClaimReleased(claimId, claim.recipient, claim.currentAmount);
    }

    /// @notice Whether a claim's challenge window has elapsed (ignores pauses).
    function claimReady(uint256 claimId) external view returns (bool) {
        Claim memory claim = claims[claimId];
        return
            claim.status == ClaimStatus.Pending
                && block.timestamp >= uint256(claim.createdAt) + uint256(challengeWindow);
    }

    /* GUARDIAN - immediate, restrict-only */

    function pauseReleases() external onlyGuardian {
        releasesPaused = true;
        emit ReleasesPaused();
    }

    function unpauseReleases() external onlyGuardian {
        releasesPaused = false;
        emit ReleasesUnpaused();
    }

    function pauseClaim(uint256 claimId) external onlyGuardian {
        if (claims[claimId].status != ClaimStatus.Pending) revert ClaimNotPending();
        claims[claimId].paused = true;
        emit ClaimPaused(claimId);
    }

    function unpauseClaim(uint256 claimId) external onlyGuardian {
        if (claims[claimId].status != ClaimStatus.Pending) revert ClaimNotPending();
        claims[claimId].paused = false;
        emit ClaimUnpaused(claimId);
    }

    /// @notice Reduces (possibly to zero) a paused pending claim. The removed amount returns to the market's
    /// bad-debt/insurance accounting through the Perp's recovery hook - never to the guardian or any other
    /// address, and the recipient cannot change.
    function reduceClaim(uint256 claimId, uint128 newAmount, bytes32 evidenceHash) external onlyGuardian {
        Claim memory claim = claims[claimId];
        if (claim.status != ClaimStatus.Pending) revert ClaimNotPending();
        if (!claim.paused) revert ClaimNotPaused();
        if (newAmount >= claim.currentAmount) revert AmountNotDecreased();

        uint128 delta = claim.currentAmount - newAmount;
        claims[claimId].currentAmount = newAmount;
        if (newAmount == 0) claims[claimId].status = ClaimStatus.Cancelled;
        totalReserved -= delta;

        USDC.safeTransfer(perp, delta);
        IPerpRecovery(perp).absorbRecovery(delta);
        emit ClaimReduced(claimId, claim.currentAmount, newAmount, evidenceHash, msg.sender);
    }

    /// @notice Lowers bucket capacity, clamping availability immediately. Refreshes with the old rate first.
    function lowerCapacity(uint128 newCapacity) external onlyGuardian {
        _refresh();
        if (newCapacity >= rateLimit.capacity) revert AmountNotDecreased();
        rateLimit.capacity = newCapacity;
        if (rateLimit.available > newCapacity) rateLimit.available = newCapacity;
        emit RateLimitSet(rateLimit.capacity, rateLimit.refillPerSecond);
    }

    /// @notice Lowers the refill rate. Refreshes with the old rate first.
    function lowerRefill(uint128 newRefillPerSecond) external onlyGuardian {
        _refresh();
        if (newRefillPerSecond >= rateLimit.refillPerSecond) revert AmountNotDecreased();
        rateLimit.refillPerSecond = newRefillPerSecond;
        emit RateLimitSet(rateLimit.capacity, rateLimit.refillPerSecond);
    }

    /// @notice Atomically disables the instant path: new payouts queue instead of releasing. Matured escrow
    /// claims are unaffected; use pauseReleases to block those.
    function disableInstant() external onlyGuardian {
        _refresh();
        rateLimit.capacity = 0;
        rateLimit.available = 0;
        rateLimit.refillPerSecond = 0;
        emit RateLimitSet(0, 0);
    }

    /// @notice Extends the challenge window; applies immediately to every pending, unreleased claim.
    function increaseChallengeWindow(uint48 newWindow) external onlyGuardian {
        if (newWindow <= challengeWindow) revert WindowNotIncreased();
        challengeWindow = newWindow;
        emit ChallengeWindowSet(newWindow);
    }

    /* ADMIN - timelocked loosening (Perp timelock idiom: admin submits exact calldata, execution is
       permissionless after the delay) */

    function submit(bytes calldata data) external {
        if (msg.sender != IControllerRoles(factory).controllerAdmin()) revert NotControllerAdmin();
        if (executableAt[data] != 0) revert DataAlreadyPending();
        executableAt[data] = block.timestamp + timelock;
        emit Submit(bytes4(data), data, executableAt[data]);
    }

    function revoke(bytes calldata data) external {
        if (msg.sender != IControllerRoles(factory).controllerAdmin()) revert NotControllerAdmin();
        if (executableAt[data] == 0) revert DataNotTimelocked();
        executableAt[data] = 0;
        emit Revoke(msg.sender, bytes4(data), data);
    }

    function _consumeTimelock() internal {
        if (executableAt[msg.data] == 0) revert DataNotTimelocked();
        if (block.timestamp < executableAt[msg.data]) revert TimelockNotExpired();
        executableAt[msg.data] = 0;
        emit Accept(msg.sig, msg.data);
    }

    /// @notice Sets bucket capacity and refill rate. Refreshes with the old configuration first and clamps
    /// availability to the new capacity.
    function setRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external {
        _consumeTimelock();
        _refresh();
        rateLimit.capacity = newCapacity;
        rateLimit.refillPerSecond = newRefillPerSecond;
        if (rateLimit.available > newCapacity) rateLimit.available = newCapacity;
        emit RateLimitSet(newCapacity, newRefillPerSecond);
    }

    /// @notice Sets the challenge window. Reductions only take effect through this timelocked path.
    function setChallengeWindow(uint48 newWindow) external {
        _consumeTimelock();
        challengeWindow = newWindow;
        emit ChallengeWindowSet(newWindow);
    }

    function setTimelock(uint256 newTimelock) external {
        _consumeTimelock();
        timelock = newTimelock;
        emit SetTimelock(newTimelock);
    }

    /* INTERNAL */

    /// @dev Accrues refill up to now, saturating at capacity. Unused refill never accumulates beyond it.
    function _refresh() internal {
        ExitRateLimit memory limit = rateLimit;
        uint256 refilled =
            uint256(limit.available) + (block.timestamp - uint256(limit.lastUpdated)) * uint256(limit.refillPerSecond);
        rateLimit.available = uint128(FixedPointMathLib.min(refilled, uint256(limit.capacity)));
        rateLimit.lastUpdated = uint48(block.timestamp);
    }
}
