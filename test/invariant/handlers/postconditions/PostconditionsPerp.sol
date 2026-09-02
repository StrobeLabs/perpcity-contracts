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
    AdjustMakerHandlerParams,
    AdjustTakerHandlerParams,
    BackstopMakerHandlerParams,
    BackstopTakerHandlerParams,
    DonateHandlerParams,
    LiquidateMakerHandlerParams,
    LiquidateTakerHandlerParams,
    OpenMakerHandlerParams,
    OpenTakerHandlerParams
} from "../preconditions/PreconditionsPerp.sol";

abstract contract PostconditionsPerp is PostconditionsBase {
    function _openMakerPostconditions(bool success, bytes memory returnData, OpenMakerHandlerParams memory p) internal {
        if (success) {
            uint256 posId = abi.decode(returnData, (uint256));
            store.addPosition(posId);
            store.setExpectedOwner(posId, p.params.holder);
            store.recordUsdcIn(p.params.margin);
            store.bumpOpen();
        } else {
            _checkAllowedError(success, returnData, _perpWriteErrors());
        }
    }

    function _adjustMakerPostconditions(bool success, bytes memory returnData, AdjustMakerHandlerParams memory p)
        internal
    {
        if (success) {
            if (p.params.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.params.marginDelta)));
            if (_isEconomicallyClosed(p.params.posId)) {
                store.closePosition(p.params.posId);
                store.bumpClose();
            }
        } else {
            _checkAllowedError(success, returnData, _perpWriteErrors());
        }
    }

    function _liquidateMakerPostconditions(bool success, bytes memory returnData, LiquidateMakerHandlerParams memory p)
        internal
    {
        if (success) {
            _syncAfterExit(p.posId);
            store.bumpLiquidate();
        } else {
            _checkAllowedError(
                success,
                returnData,
                _withExtras(_perpWriteErrors(), NotLiquidatable.selector, HealthNotImproved.selector)
            );
        }
    }

    function _backstopMakerPostconditions(bool success, bytes memory returnData, BackstopMakerHandlerParams memory p)
        internal
    {
        if (success) {
            store.setExpectedOwner(p.posId, p.positionRecipient);
            store.recordUsdcIn(p.marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), NotLiquidatable.selector));
        }
    }

    function _openTakerPostconditions(bool success, bytes memory returnData, OpenTakerHandlerParams memory p) internal {
        if (success) {
            uint256 posId = abi.decode(returnData, (uint256));
            store.addPosition(posId);
            store.setExpectedOwner(posId, p.params.holder);
            store.recordUsdcIn(p.params.margin);
            store.bumpOpen();
        } else {
            _checkAllowedError(success, returnData, _perpWriteErrors());
        }
    }

    function _adjustTakerPostconditions(bool success, bytes memory returnData, AdjustTakerHandlerParams memory p)
        internal
    {
        if (success) {
            if (p.params.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.params.marginDelta)));
            if (_isEconomicallyClosed(p.params.posId)) {
                store.closePosition(p.params.posId);
                store.bumpClose();
            }
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), ReduceOnlyViolated.selector));
        }
    }

    function _liquidateTakerPostconditions(bool success, bytes memory returnData, LiquidateTakerHandlerParams memory p)
        internal
    {
        if (success) {
            _syncAfterExit(p.posId);
            store.bumpLiquidate();
        } else {
            _checkAllowedError(
                success,
                returnData,
                _withExtras(_perpWriteErrors(), NotLiquidatable.selector, HealthNotImproved.selector)
            );
        }
    }

    function _backstopTakerPostconditions(bool success, bytes memory returnData, BackstopTakerHandlerParams memory p)
        internal
    {
        if (success) {
            store.setExpectedOwner(p.posId, p.positionRecipient);
            store.recordUsdcIn(p.marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), NotLiquidatable.selector));
        }
    }

    function _donatePostconditions(bool success, bytes memory returnData, DonateHandlerParams memory p) internal {
        if (success) store.recordUsdcIn(p.amount);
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
