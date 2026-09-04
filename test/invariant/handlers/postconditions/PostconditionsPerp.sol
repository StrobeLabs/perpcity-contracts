// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PostconditionsBase} from "./PostconditionsBase.sol";
import {
    DonationsRestricted,
    NotLiquidatable,
    HealthNotImproved,
    ReduceOnlyViolated,
    AmountNotDecreased
} from "../../../../src/libraries/Errors.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    OpenMakerParams,
    OpenTakerParams
} from "../../../../src/libraries/Structs.sol";

abstract contract PostconditionsPerp is PostconditionsBase {
    function _openMakerPostconditions(bool success, bytes memory returnData, OpenMakerParams memory p) internal {
        if (success) {
            uint256 posId = abi.decode(returnData, (uint256));
            store.addPosition(posId);
            store.setExpectedOwner(posId, p.holder);
            store.recordUsdcIn(p.margin);
            store.bumpOpen();
        } else {
            _checkAllowedError(success, returnData, _perpWriteErrors());
        }
    }

    function _adjustMakerPostconditions(bool success, bytes memory returnData, AdjustMakerParams memory p) internal {
        if (success) {
            if (p.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.marginDelta)));
            if (_isEconomicallyClosed(p.posId)) {
                store.closePosition(p.posId);
                store.bumpClose();
            }
        } else {
            _checkAllowedError(success, returnData, _perpWriteErrors());
        }
    }

    function _liquidateMakerPostconditions(bool success, bytes memory returnData, uint256 posId) internal {
        if (success) {
            _syncAfterExit(posId);
            store.bumpLiquidate();
        } else {
            _checkAllowedError(
                success,
                returnData,
                _withExtras(_perpWriteErrors(), NotLiquidatable.selector, HealthNotImproved.selector)
            );
        }
    }

    function _backstopMakerPostconditions(
        bool success,
        bytes memory returnData,
        uint256 posId,
        uint128 marginIn,
        address positionRecipient
    ) internal {
        if (success) {
            store.setExpectedOwner(posId, positionRecipient);
            store.recordUsdcIn(marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), NotLiquidatable.selector));
        }
    }

    function _openTakerPostconditions(bool success, bytes memory returnData, OpenTakerParams memory p) internal {
        if (success) {
            uint256 posId = abi.decode(returnData, (uint256));
            store.addPosition(posId);
            store.setExpectedOwner(posId, p.holder);
            store.recordUsdcIn(p.margin);
            store.bumpOpen();
        } else {
            _checkAllowedError(success, returnData, _perpWriteErrors());
        }
    }

    function _adjustTakerPostconditions(bool success, bytes memory returnData, AdjustTakerParams memory p) internal {
        if (success) {
            if (p.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.marginDelta)));
            if (_isEconomicallyClosed(p.posId)) {
                store.closePosition(p.posId);
                store.bumpClose();
            }
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), ReduceOnlyViolated.selector));
        }
    }

    function _liquidateTakerPostconditions(bool success, bytes memory returnData, uint256 posId) internal {
        if (success) {
            _syncAfterExit(posId);
            store.bumpLiquidate();
        } else {
            _checkAllowedError(
                success,
                returnData,
                _withExtras(_perpWriteErrors(), NotLiquidatable.selector, HealthNotImproved.selector)
            );
        }
    }

    function _backstopTakerPostconditions(
        bool success,
        bytes memory returnData,
        uint256 posId,
        uint128 marginIn,
        address positionRecipient
    ) internal {
        if (success) {
            store.setExpectedOwner(posId, positionRecipient);
            store.recordUsdcIn(marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), NotLiquidatable.selector));
        }
    }

    function _donatePostconditions(bool success, bytes memory returnData, uint128 amount) internal {
        if (success) store.recordUsdcIn(amount);
        else _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), DonationsRestricted.selector));
    }

    function _touchPostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _perpWriteErrors());
    }

    function _syncProtocolFeePostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _perpWriteErrors());
    }

    function _collectFeesPostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _perpWriteErrors());
    }

    function _setDonationsPostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _perpWriteErrors());
    }

    function _tvlCapPostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), AmountNotDecreased.selector));
    }
}
