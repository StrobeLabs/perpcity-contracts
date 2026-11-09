// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Errors } from "src/libraries/Errors.sol";
import { PostconditionsBase } from "./PostconditionsBase.sol";

abstract contract PostconditionsWithdrawal is PostconditionsBase {
    function _wcErrors() internal pure returns (bytes4[] memory e) {
        e = new bytes4[](10);
        e[0] = Errors.ClaimNotPending.selector;
        e[1] = Errors.ClaimNotReady.selector;
        e[2] = Errors.ClaimIsPaused.selector;
        e[3] = Errors.ClaimNotPaused.selector;
        e[4] = Errors.ReleasesArePaused.selector;
        e[5] = Errors.AmountNotDecreased.selector;
        e[6] = Errors.WindowNotIncreased.selector;
        e[7] = Errors.ZeroWindow.selector;
        e[8] = Errors.NotGuardian.selector;
        e[9] = Errors.NotGovernor.selector;
    }

    function _wcPostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _wcErrors());
    }

    function _releasePostconditions(bool success, bytes memory returnData, bool mustSucceed) internal {
        if (success) store.bumpRelease();
        else if (mustSucceed) _checkAllowedError(false, returnData, new bytes4[](0));
        else _wcPostconditions(success, returnData);
    }

    function _pauseReleasesPostconditions(bool success, bytes memory returnData) internal {
        _wcPostconditions(success, returnData);
    }

    function _unpauseReleasesPostconditions(bool success, bytes memory returnData) internal {
        _wcPostconditions(success, returnData);
    }

    function _pauseClaimPostconditions(bool success, bytes memory returnData) internal {
        _wcPostconditions(success, returnData);
    }

    function _unpauseClaimPostconditions(bool success, bytes memory returnData) internal {
        _wcPostconditions(success, returnData);
    }

    function _reduceClaimPostconditions(bool success, bytes memory returnData) internal {
        if (success) store.bumpReduce();
        else _wcPostconditions(success, returnData);
    }

    function _rateLimitPostconditions(bool success, bytes memory returnData) internal {
        _wcPostconditions(success, returnData);
    }

    function _challengeWindowPostconditions(bool success, bytes memory returnData) internal {
        _wcPostconditions(success, returnData);
    }
}
