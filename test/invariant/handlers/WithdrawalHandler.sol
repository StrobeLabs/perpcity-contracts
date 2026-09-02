// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./preconditions/PreconditionsWithdrawal.sol";
import {PostconditionsWithdrawal} from "./postconditions/PostconditionsWithdrawal.sol";
import {WithdrawalController} from "../../../src/WithdrawalController.sol";

abstract contract WithdrawalHandler is PreconditionsWithdrawal, PostconditionsWithdrawal {
    function release(uint256 claimSeed) external {
        ClaimHandlerParams memory p = _releasePreconditions(claimSeed);
        (bool success, bytes memory rd) =
            _call(p.caller, address(controller), abi.encodeCall(WithdrawalController.release, (p.claimId)));
        _releasePostconditions(success, rd);
    }

    function pauseReleases() external {
        (bool success, bytes memory rd) =
            _call(FEE_RECIPIENT, address(controller), abi.encodeCall(WithdrawalController.pauseReleases, ()));
        _pauseReleasesPostconditions(success, rd);
    }

    function unpauseReleases() external {
        (bool success, bytes memory rd) =
            _call(governor, address(controller), abi.encodeCall(WithdrawalController.unpauseReleases, ()));
        _unpauseReleasesPostconditions(success, rd);
    }

    function pauseClaim(uint256 claimSeed) external {
        ClaimHandlerParams memory p = _pauseClaimPreconditions(claimSeed);
        (bool success, bytes memory rd) =
            _call(p.caller, address(controller), abi.encodeCall(WithdrawalController.pauseClaim, (p.claimId)));
        _pauseClaimPostconditions(success, rd);
    }

    function unpauseClaim(uint256 claimSeed) external {
        ClaimHandlerParams memory p = _unpauseClaimPreconditions(claimSeed);
        (bool success, bytes memory rd) =
            _call(p.caller, address(controller), abi.encodeCall(WithdrawalController.unpauseClaim, (p.claimId)));
        _unpauseClaimPostconditions(success, rd);
    }

    function reduceClaim(uint256 claimSeed, uint256 amountSeed) external {
        ReduceClaimHandlerParams memory p = _reduceClaimPreconditions(claimSeed, amountSeed);
        (bool success, bytes memory rd) = _call(
            p.caller,
            address(controller),
            abi.encodeCall(WithdrawalController.reduceClaim, (p.claimId, p.newAmount, p.evidenceHash))
        );
        _reduceClaimPostconditions(success, rd);
    }

    function lowerRateLimit(uint128 capSeed, uint128 refillSeed) external {
        RateLimitHandlerParams memory p = _lowerRateLimitPreconditions(capSeed, refillSeed);
        (bool success, bytes memory rd) = _call(
            p.caller,
            address(controller),
            abi.encodeCall(WithdrawalController.lowerRateLimit, (p.newCapacity, p.newRefillPerSecond))
        );
        _rateLimitPostconditions(success, rd);
    }

    function increaseChallengeWindow(uint48 windowSeed) external {
        ChallengeWindowHandlerParams memory p = _increaseChallengeWindowPreconditions(windowSeed);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(
            p.caller, address(controller), abi.encodeCall(WithdrawalController.increaseChallengeWindow, (p.newWindow))
        );
        _challengeWindowPostconditions(success, rd);
    }

    function setRateLimit(uint128 capSeed, uint128 refillSeed) external {
        RateLimitHandlerParams memory p = _setRateLimitPreconditions(capSeed, refillSeed);
        (bool success, bytes memory rd) = _call(
            p.caller,
            address(controller),
            abi.encodeCall(WithdrawalController.setRateLimit, (p.newCapacity, p.newRefillPerSecond))
        );
        _rateLimitPostconditions(success, rd);
    }

    function setChallengeWindow(uint48 windowSeed) external {
        ChallengeWindowHandlerParams memory p = _setChallengeWindowPreconditions(windowSeed);
        (bool success, bytes memory rd) =
            _call(p.caller, address(controller), abi.encodeCall(WithdrawalController.setChallengeWindow, (p.newWindow)));
        _challengeWindowPostconditions(success, rd);
    }
}
