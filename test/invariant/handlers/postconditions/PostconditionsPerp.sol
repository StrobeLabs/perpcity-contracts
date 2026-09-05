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
            _perpWritePostconditions(success, returnData);
        }
    }

    function _adjustMakerPostconditions(bool success, bytes memory returnData, AdjustMakerParams memory p) internal {
        if (success) {
            _settleQuote(p.posId);
            store.recordSettledFunding(pendingFundingBefore);
            if (p.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.marginDelta)));
            if (p.liquidityDelta != 0) store.bumpSwap();
            if (_isEconomicallyClosed(p.posId)) store.closePosition(p.posId);
        } else {
            _perpWritePostconditions(success, returnData);
        }
    }

    function _liquidateMakerPostconditions(bool success, bytes memory returnData, uint256 posId) internal {
        if (success) {
            _settleQuote(posId);
            store.recordSettledFunding(pendingFundingBefore);
            _syncAfterExit(posId);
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
            store.recordSettledFunding(pendingFundingBefore);
            store.setExpectedOwner(posId, positionRecipient);
            store.recordUsdcIn(marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), NotLiquidatable.selector));
        }
    }

    function _openTakerPostconditions(bool success, bytes memory returnData, OpenTakerParams memory p) internal {
        _settleBandCheck(success);
        if (success) {
            uint256 posId = abi.decode(returnData, (uint256));
            store.addPosition(posId);
            store.setExpectedOwner(posId, p.holder);
            store.recordUsdcIn(p.margin);
            store.bumpOpen();
            store.bumpSwap();
        } else {
            _perpWritePostconditions(success, returnData);
        }
    }

    function _adjustTakerPostconditions(bool success, bytes memory returnData, AdjustTakerParams memory p) internal {
        _settleBandCheck(success);
        if (success) {
            _settleQuote(p.posId);
            store.recordSettledFunding(pendingFundingBefore);
            if (p.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.marginDelta)));
            if (p.perpDelta != 0) store.bumpSwap();
            if (_isEconomicallyClosed(p.posId)) store.closePosition(p.posId);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), ReduceOnlyViolated.selector));
        }
    }

    function _liquidateTakerPostconditions(bool success, bytes memory returnData, uint256 posId) internal {
        _settleBandCheck(success);
        if (success) {
            _settleQuote(posId);
            store.recordSettledFunding(pendingFundingBefore);
            _syncAfterExit(posId);
            store.bumpSwap();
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
            store.recordSettledFunding(pendingFundingBefore);
            store.setExpectedOwner(posId, positionRecipient);
            store.recordUsdcIn(marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), NotLiquidatable.selector));
        }
    }

    function _donatePostconditions(bool success, bytes memory returnData, uint128 amount) internal {
        if (success) {
            store.recordUsdcIn(amount);
            store.addInsuranceIn(amount);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), DonationsRestricted.selector));
        }
    }

    function _touchPostconditions(bool success, bytes memory returnData) internal {
        _perpWritePostconditions(success, returnData);
    }

    function _syncProtocolFeePostconditions(bool success, bytes memory returnData) internal {
        _perpWritePostconditions(success, returnData);
    }

    function _collectFeesPostconditions(bool success, bytes memory returnData) internal {
        _perpWritePostconditions(success, returnData);
    }

    function _setDonationsPostconditions(bool success, bytes memory returnData) internal {
        _perpWritePostconditions(success, returnData);
    }

    function _tvlCapPostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), AmountNotDecreased.selector));
    }
}
