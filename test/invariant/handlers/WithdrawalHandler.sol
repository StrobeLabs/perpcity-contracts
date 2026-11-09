// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { USDC } from "src/libraries/Constants.sol";
import { ClaimStatus } from "src/libraries/Structs.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { PostconditionsWithdrawal } from "./postconditions/PostconditionsWithdrawal.sol";
import { PreconditionsWithdrawal } from "./preconditions/PreconditionsWithdrawal.sol";

abstract contract WithdrawalHandler is PreconditionsWithdrawal, PostconditionsWithdrawal {
    function release(uint256 claimSeed) public {
        uint256 claimId = _releasePreconditions(claimSeed);
        bool mustSucceed;
        {
            (, uint128 currentAmount,, uint48 createdAt, ClaimStatus status, bool paused) = controller.claims(claimId);
            mustSucceed = status == ClaimStatus.Pending && !paused && !controller.releasesPaused()
                && block.timestamp >= uint256(createdAt) + uint256(controller.challengeWindow())
                && controller.totalReserved() >= currentAmount
                && SafeTransferLib.balanceOf(USDC, address(controller)) >= currentAmount;
        }
        (bool success, bytes memory rd) =
            _call(address(controller), abi.encodeCall(WithdrawalController.release, (claimId)));
        _releasePostconditions(success, rd, mustSucceed);
    }

    function pauseReleases() public {
        caller = FEE_RECIPIENT;
        (bool success, bytes memory rd) =
            _call(address(controller), abi.encodeCall(WithdrawalController.pauseReleases, ()));
        _pauseReleasesPostconditions(success, rd);
    }

    function unpauseReleases() public {
        caller = governor;
        (bool success, bytes memory rd) =
            _call(address(controller), abi.encodeCall(WithdrawalController.unpauseReleases, ()));
        _unpauseReleasesPostconditions(success, rd);
    }

    function pauseClaim(uint256 claimSeed) public {
        uint256 claimId = _pauseClaimPreconditions(claimSeed);
        (bool success, bytes memory rd) =
            _call(address(controller), abi.encodeCall(WithdrawalController.pauseClaim, (claimId)));
        _pauseClaimPostconditions(success, rd);
    }

    function unpauseClaim(uint256 claimSeed) public {
        uint256 claimId = _unpauseClaimPreconditions(claimSeed);
        (bool success, bytes memory rd) =
            _call(address(controller), abi.encodeCall(WithdrawalController.unpauseClaim, (claimId)));
        _unpauseClaimPostconditions(success, rd);
    }

    function reduceClaim(uint256 claimSeed, uint256 amountSeed) public {
        (uint256 claimId, uint128 newAmount, bytes32 evidenceHash) = _reduceClaimPreconditions(claimSeed, amountSeed);
        (bool success, bytes memory rd) = _call(
            address(controller), abi.encodeCall(WithdrawalController.reduceClaim, (claimId, newAmount, evidenceHash))
        );
        _reduceClaimPostconditions(success, rd);
    }

    function lowerRateLimit(uint128 capSeed, uint128 refillSeed) public {
        (uint128 newCapacity, uint128 newRefillPerSecond) = _lowerRateLimitPreconditions(capSeed, refillSeed);
        (bool success, bytes memory rd) = _call(
            address(controller), abi.encodeCall(WithdrawalController.lowerRateLimit, (newCapacity, newRefillPerSecond))
        );
        _rateLimitPostconditions(success, rd);
    }

    function increaseChallengeWindow(uint48 windowSeed) public {
        uint48 newWindow = _increaseChallengeWindowPreconditions(windowSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(address(controller), abi.encodeCall(WithdrawalController.increaseChallengeWindow, (newWindow)));
        _challengeWindowPostconditions(success, rd);
    }

    function setRateLimit(uint128 capSeed, uint128 refillSeed) public {
        (uint128 newCapacity, uint128 newRefillPerSecond) = _setRateLimitPreconditions(capSeed, refillSeed);
        (bool success, bytes memory rd) = _call(
            address(controller), abi.encodeCall(WithdrawalController.setRateLimit, (newCapacity, newRefillPerSecond))
        );
        _rateLimitPostconditions(success, rd);
    }

    function setChallengeWindow(uint48 windowSeed) public {
        uint48 newWindow = _setChallengeWindowPreconditions(windowSeed);
        (bool success, bytes memory rd) =
            _call(address(controller), abi.encodeCall(WithdrawalController.setChallengeWindow, (newWindow)));
        _challengeWindowPostconditions(success, rd);
    }
}
