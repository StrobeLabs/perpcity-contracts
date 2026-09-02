// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {HandlerBase} from "../HandlerBase.sol";

struct ClaimHandlerParams {
    address caller;
    uint256 claimId;
}

struct ReduceClaimHandlerParams {
    address caller;
    uint256 claimId;
    uint128 newAmount;
    bytes32 evidenceHash;
}

struct RateLimitHandlerParams {
    address caller;
    uint128 newCapacity;
    uint128 newRefillPerSecond;
}

struct ChallengeWindowHandlerParams {
    address caller;
    uint48 newWindow;
}

abstract contract PreconditionsWithdrawal is HandlerBase {
    function _releasePreconditions(uint256 claimSeed) internal view returns (ClaimHandlerParams memory p) {
        p.caller = actors.pick(claimSeed);
        p.claimId = _pickClaimId(claimSeed);
    }

    function _pauseClaimPreconditions(uint256 claimSeed) internal view returns (ClaimHandlerParams memory p) {
        p.caller = FEE_RECIPIENT;
        p.claimId = _pickClaimId(claimSeed);
    }

    function _unpauseClaimPreconditions(uint256 claimSeed) internal view returns (ClaimHandlerParams memory p) {
        p.caller = governor;
        p.claimId = _pickClaimId(claimSeed);
    }

    function _reduceClaimPreconditions(uint256 claimSeed, uint256 amountSeed)
        internal
        view
        returns (ReduceClaimHandlerParams memory p)
    {
        uint256 claimId = _pickClaimId(claimSeed);
        p.caller = FEE_RECIPIENT;
        p.claimId = claimId;
        p.evidenceHash = bytes32(claimSeed);
        (, uint128 currentAmount,,,,) = controller.claims(claimId);
        if (currentAmount == 0) {
            p.newAmount = 0;
            return p;
        }
        p.newAmount = uint128(_hbound(amountSeed, 0, uint256(currentAmount) - 1));
    }

    function _lowerRateLimitPreconditions(uint128 capSeed, uint128 refillSeed)
        internal
        view
        returns (RateLimitHandlerParams memory p)
    {
        (uint128 capacity,, uint128 refillPerSecond,) = controller.rateLimit();
        p.caller = FEE_RECIPIENT;
        p.newCapacity = uint128(_hbound(uint256(capSeed), 0, capacity));
        p.newRefillPerSecond = uint128(_hbound(uint256(refillSeed), 0, refillPerSecond));
    }

    function _increaseChallengeWindowPreconditions(uint48 windowSeed)
        internal
        view
        returns (ChallengeWindowHandlerParams memory p)
    {
        uint48 current = controller.challengeWindow();
        if (current == type(uint48).max) return p;
        uint256 hi = uint256(current) + 1 days;
        if (hi > type(uint48).max) hi = type(uint48).max;
        p.caller = FEE_RECIPIENT;
        p.newWindow = uint48(_hbound(uint256(windowSeed), uint256(current) + 1, hi));
    }

    function _setRateLimitPreconditions(uint128 capSeed, uint128 refillSeed)
        internal
        view
        returns (RateLimitHandlerParams memory p)
    {
        p.caller = governor;
        p.newCapacity = uint128(_hbound(uint256(capSeed), 0, 100_000e6));
        p.newRefillPerSecond = uint128(_hbound(uint256(refillSeed), 0, 500e6));
    }

    function _setChallengeWindowPreconditions(uint48 windowSeed)
        internal
        view
        returns (ChallengeWindowHandlerParams memory p)
    {
        p.caller = governor;
        p.newWindow = uint48(_hbound(uint256(windowSeed), 1, 7 days));
    }
}
