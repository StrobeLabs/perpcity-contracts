// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { HandlerBase } from "../HandlerBase.sol";

abstract contract PreconditionsWithdrawal is HandlerBase {
    function _releasePreconditions(uint256 claimSeed) internal returns (uint256 claimId) {
        caller = actors.pick(claimSeed);
        claimId = _pickClaimId(claimSeed);
    }

    function _pauseClaimPreconditions(uint256 claimSeed) internal returns (uint256 claimId) {
        caller = FEE_RECIPIENT;
        claimId = _pickClaimId(claimSeed);
    }

    function _unpauseClaimPreconditions(uint256 claimSeed) internal returns (uint256 claimId) {
        caller = governor;
        claimId = _pickClaimId(claimSeed);
    }

    function _reduceClaimPreconditions(
        uint256 claimSeed,
        uint256 amountSeed
    )
        internal
        returns (uint256 claimId, uint128 newAmount, bytes32 evidenceHash)
    {
        caller = FEE_RECIPIENT;
        claimId = _pickClaimId(claimSeed);
        evidenceHash = bytes32(claimSeed);
        (, uint128 currentAmount,,,,) = controller.claims(claimId);
        if (currentAmount == 0) return (claimId, newAmount, evidenceHash);
        newAmount = uint128(_bound(amountSeed, 0, uint256(currentAmount) - 1));
    }

    function _lowerRateLimitPreconditions(
        uint128 capSeed,
        uint128 refillSeed
    )
        internal
        returns (uint128 newCapacity, uint128 newRefillPerSecond)
    {
        caller = FEE_RECIPIENT;
        (uint128 capacity,, uint128 refillPerSecond,) = controller.rateLimit();
        newCapacity = uint128(_bound(uint256(capSeed), 0, capacity));
        newRefillPerSecond = uint128(_bound(uint256(refillSeed), 0, refillPerSecond));
    }

    function _increaseChallengeWindowPreconditions(uint48 windowSeed) internal returns (uint48 newWindow) {
        caller = address(0);
        uint48 current = controller.challengeWindow();
        if (current == type(uint48).max) return newWindow;
        uint256 hi = uint256(current) + 1 days;
        if (hi > type(uint48).max) hi = type(uint48).max;
        caller = FEE_RECIPIENT;
        newWindow = uint48(_bound(uint256(windowSeed), uint256(current) + 1, hi));
    }

    function _setRateLimitPreconditions(
        uint128 capSeed,
        uint128 refillSeed
    )
        internal
        returns (uint128 newCapacity, uint128 newRefillPerSecond)
    {
        caller = governor;
        newCapacity = uint128(_bound(uint256(capSeed), 0, 100_000e6));
        newRefillPerSecond = uint128(_bound(uint256(refillSeed), 0, 500e6));
    }

    function _setChallengeWindowPreconditions(uint48 windowSeed) internal returns (uint48 newWindow) {
        caller = governor;
        newWindow = uint48(_bound(uint256(windowSeed), 1, 7 days));
    }
}
