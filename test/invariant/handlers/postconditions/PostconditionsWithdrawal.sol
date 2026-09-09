// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PostconditionsBase} from "./PostconditionsBase.sol";
import {
    AmountNotDecreased,
    ClaimIsPaused,
    ClaimNotPaused,
    ClaimNotPending,
    ClaimNotReady,
    NotGovernor,
    NotGuardian,
    ReleasesArePaused,
    WindowNotIncreased,
    ZeroWindow
} from "../../../../src/libraries/Errors.sol";

abstract contract PostconditionsWithdrawal is PostconditionsBase {
    function _wcErrors() internal pure returns (bytes4[] memory e) {
        e = new bytes4[](10);
        e[0] = ClaimNotPending.selector;
        e[1] = ClaimNotReady.selector;
        e[2] = ClaimIsPaused.selector;
        e[3] = ClaimNotPaused.selector;
        e[4] = ReleasesArePaused.selector;
        e[5] = AmountNotDecreased.selector;
        e[6] = WindowNotIncreased.selector;
        e[7] = ZeroWindow.selector;
        e[8] = NotGuardian.selector;
        e[9] = NotGovernor.selector;
    }

    function _wcPostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _wcErrors());
    }

    function _releasePostconditions(bool success, bytes memory returnData) internal {
        if (success) store.bumpRelease();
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
