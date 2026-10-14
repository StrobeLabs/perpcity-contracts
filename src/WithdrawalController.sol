// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";

import {IPerp} from "./interfaces/IPerp.sol";
import {IWithdrawalController} from "./interfaces/IWithdrawalController.sol";
import {USDC} from "./libraries/Constants.sol";
import {Errors} from "./libraries/Errors.sol";
import {Claim, ClaimStatus, ExitRateLimit, WithdrawalConfig} from "./libraries/Structs.sol";

/// @title WithdrawalController
/// @notice See the documentation in {IWithdrawalController}.
contract WithdrawalController is IWithdrawalController {
    using SafeTransferLib for address;

    /// @notice The Perp this controller is permanently bound to; its owner is the guardian.
    address public perp;
    /// @notice Challenge window applied to every pending claim; readiness derives from it live.
    uint48 public challengeWindow;
    /// @notice Blocks both instant payouts (they queue instead) and claim releases while set.
    bool public releasesPaused;

    /// @notice The market's instant-payout token bucket.
    ExitRateLimit public rateLimit;

    /// @notice Escrowed claims by id. Ids are monotonically increasing and never reused.
    mapping(uint256 => Claim) public claims;
    /// @notice The next claim id to be assigned.
    uint256 public nextClaimId;
    /// @notice Total USDC reserved for pending claims; the controller's balance must always cover it.
    uint256 public totalReserved;

    /*//////////////////////////////////////////////////////////////////////////
                                     MODIFIERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Resolved live from the Perp, so a governor handoff applies immediately.
    modifier onlyGovernor() {
        require(msg.sender == IPerp(perp).governor(), Errors.NotGovernor());
        _;
    }

    /// @dev Resolved live from the Perp, so guardianship follows market ownership transfers.
    modifier onlyGuardian() {
        require(msg.sender == IPerp(perp).owner(), Errors.NotGuardian());
        _;
    }

    /// @dev Requires the caller to be the permanently bound market.
    modifier onlyPerp() {
        require(msg.sender == perp, Errors.NotPerp());
        _;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    INITIALIZER
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IWithdrawalController
    function initialize(address perp_, WithdrawalConfig memory config) external override {
        require(perp == address(0), Errors.AlreadyInitialized());
        require(perp_ != address(0), Errors.ZeroAddress());
        require(config.challengeWindow != 0, Errors.ZeroWindow());
        perp = perp_;
        challengeWindow = config.challengeWindow;
        rateLimit = ExitRateLimit({
            capacity: config.capacity,
            available: config.capacity,
            refillPerSecond: config.refillPerSecond,
            lastUpdated: uint48(block.timestamp)
        });
        nextClaimId = 1;
        emit ControllerInitialized(perp_, config.capacity, config.refillPerSecond, config.challengeWindow);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    PERP-FACING
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IWithdrawalController
    function requestPayout(address recipient, uint128 amount) external override onlyPerp returns (bool instant) {
        // A zero recipient reverts on transfer anyway; rejecting it here stops the queued path from minting
        // a claim that can never be released.
        require(recipient != address(0), Errors.ZeroAddress());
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

    /*//////////////////////////////////////////////////////////////////////////
                                      RELEASE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IWithdrawalController
    function release(uint256 claimId) external override {
        Claim memory claim = claims[claimId];
        require(claim.status == ClaimStatus.Pending, Errors.ClaimNotPending());
        require(!releasesPaused, Errors.ReleasesArePaused());
        require(!claim.paused, Errors.ClaimIsPaused());
        require(_matured(claim.createdAt), Errors.ClaimNotReady());

        claims[claimId].status = ClaimStatus.Completed;
        totalReserved -= claim.currentAmount;
        USDC.safeTransfer(claim.recipient, claim.currentAmount);
        emit ClaimReleased(claimId, claim.recipient, claim.currentAmount);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      GUARDIAN
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IWithdrawalController
    function increaseChallengeWindow(uint48 newWindow) external onlyGuardian {
        require(newWindow > challengeWindow, Errors.WindowNotIncreased());
        challengeWindow = newWindow;
        emit ChallengeWindowSet(newWindow);
    }

    /// @inheritdoc IWithdrawalController
    function lowerRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external onlyGuardian {
        _refresh();
        require(
            newCapacity <= rateLimit.capacity && newRefillPerSecond <= rateLimit.refillPerSecond,
            Errors.AmountNotDecreased()
        );
        _setRateLimit(newCapacity, newRefillPerSecond);
    }

    /// @inheritdoc IWithdrawalController
    function pauseClaim(uint256 claimId) external onlyGuardian {
        require(claims[claimId].status == ClaimStatus.Pending, Errors.ClaimNotPending());
        claims[claimId].paused = true;
        emit ClaimPaused(claimId);
    }

    /// @inheritdoc IWithdrawalController
    function pauseReleases() external onlyGuardian {
        releasesPaused = true;
        emit ReleasesPaused();
    }

    /// @inheritdoc IWithdrawalController
    function reduceClaim(uint256 claimId, uint128 newAmount, bytes32 evidenceHash) external onlyGuardian {
        Claim memory claim = claims[claimId];
        require(claim.status == ClaimStatus.Pending, Errors.ClaimNotPending());
        require(claim.paused, Errors.ClaimNotPaused());
        require(newAmount < claim.currentAmount, Errors.AmountNotDecreased());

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

    /*//////////////////////////////////////////////////////////////////////////
                                      GOVERNOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IWithdrawalController
    function setChallengeWindow(uint48 newWindow) external onlyGovernor {
        require(newWindow != 0, Errors.ZeroWindow());
        challengeWindow = newWindow;
        emit ChallengeWindowSet(newWindow);
    }

    /// @inheritdoc IWithdrawalController
    function setRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) external onlyGovernor {
        _refresh();
        _setRateLimit(newCapacity, newRefillPerSecond);
    }

    /// @inheritdoc IWithdrawalController
    function unpauseClaim(uint256 claimId) external onlyGovernor {
        require(claims[claimId].status == ClaimStatus.Pending, Errors.ClaimNotPending());
        claims[claimId].paused = false;
        emit ClaimUnpaused(claimId);
    }

    /// @inheritdoc IWithdrawalController
    function unpauseReleases() external onlyGovernor {
        releasesPaused = false;
        emit ReleasesUnpaused();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      PRIVATE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Claim readiness derives from the market's CURRENT window, so guardian increases apply retroactively to
    /// pending claims.
    ///
    /// @param createdAt The claim creation timestamp in seconds.
    /// @return Whether the current challenge window has elapsed.
    function _matured(uint48 createdAt) private view returns (bool) {
        return block.timestamp >= uint256(createdAt) + uint256(challengeWindow);
    }

    /// @dev Accrues refill up to now, saturating at capacity. Unused refill never accumulates beyond it.
    function _refresh() private {
        uint256 refilled = uint256(rateLimit.available) + (block.timestamp - uint256(rateLimit.lastUpdated))
            * uint256(rateLimit.refillPerSecond);
        rateLimit.available = uint128(FixedPointMathLib.min(refilled, uint256(rateLimit.capacity)));
        rateLimit.lastUpdated = uint48(block.timestamp);
    }

    /// @dev Callers must _refresh() first so accrual runs under the old configuration; availability is then clamped
    /// so it never exceeds the new capacity.
    ///
    /// @param newCapacity The new instant-payout capacity in USDC decimals.
    /// @param newRefillPerSecond The new capacity restored per second, in USDC decimals.
    function _setRateLimit(uint128 newCapacity, uint128 newRefillPerSecond) private {
        rateLimit.capacity = newCapacity;
        rateLimit.refillPerSecond = newRefillPerSecond;
        if (rateLimit.available > newCapacity) rateLimit.available = newCapacity;
        emit RateLimitSet(newCapacity, newRefillPerSecond);
    }
}
