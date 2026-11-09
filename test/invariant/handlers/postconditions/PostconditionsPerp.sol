// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Errors } from "src/libraries/Errors.sol";
import {
    AdjustMakerParams,
    MoveMakerParams,
    AdjustTakerParams,
    OpenMakerParams,
    OpenTakerParams
} from "src/libraries/Structs.sol";
import { PostconditionsBase } from "./PostconditionsBase.sol";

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
            _settleFunding();
            if (p.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.marginDelta)));
            if (p.liquidityDelta != 0) store.bumpSwap();
            if (_isEconomicallyClosed(p.posId)) store.closePosition(p.posId);
        } else {
            _perpWritePostconditions(success, returnData);
        }
    }

    function _moveMakerPostconditions(bool success, bytes memory returnData, MoveMakerParams memory p) internal {
        if (success) {
            _settleQuote(p.posId);
            _settleFunding();
            if (p.marginDelta > 0) store.recordUsdcIn(uint128(p.marginDelta));
            // Each liquidity leg can incur pool-favouring principal rounding.
            store.bumpSwap();
            store.bumpSwap();
            if (
                perp.nextPosId() != preNextPosId || perp.makerDetails(p.posId).liquidity != p.liquidity
                    || perp.positionOwner(p.posId) != store.expectedOwner(p.posId)
            ) flowMismatch = true;
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), Errors.IdenticalTicks.selector));
        }
    }

    function _liquidateMakerPostconditions(bool success, bytes memory returnData, uint256 posId) internal {
        if (success) {
            _settleQuote(posId);
            _settleFunding();
            _syncAfterExit(posId);
        } else {
            _checkAllowedError(
                success,
                returnData,
                _withExtras(_perpWriteErrors(), Errors.NotLiquidatable.selector, Errors.HealthNotImproved.selector)
            );
        }
    }

    function _backstopMakerPostconditions(
        bool success,
        bytes memory returnData,
        uint256 posId,
        uint128 marginIn,
        address positionRecipient
    )
        internal
    {
        if (success) {
            _settleFunding();
            store.setExpectedOwner(posId, positionRecipient);
            store.recordUsdcIn(marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), Errors.NotLiquidatable.selector));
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

    function _adjustTakerPostconditions(
        bool success,
        bytes memory returnData,
        AdjustTakerParams memory p,
        int128 oldBase
    )
        internal
    {
        _settleBandCheck(success);
        if (success) {
            _settleQuote(p.posId);
            _settleFunding();
            if (p.marginDelta > 0) store.recordUsdcIn(uint256(uint128(p.marginDelta)));
            if (p.perpDelta != 0) store.bumpSwap();
            if (_isEconomicallyClosed(p.posId)) store.closePosition(p.posId);
        } else {
            bool reduction = (oldBase > 0 && p.perpDelta < 0 && p.perpDelta >= -int256(oldBase))
                || (oldBase < 0 && p.perpDelta > 0 && p.perpDelta <= -int256(oldBase));
            bool noNewExposure = reduction || p.perpDelta == 0;
            if (noNewExposure) _checkCloseFailure(returnData, p.perpDelta, false, true);
            _checkAllowedError(false, returnData, _withExtra(_perpWriteErrors(), Errors.ReduceOnlyViolated.selector));
        }
    }

    function _checkCloseFailure(bytes memory returnData, int256 delta, bool terminal, bool checkCapacity) private {
        bytes4 selector = bytes4(_unwrapRevert(returnData));
        if (selector == Errors.InsufficientLiquidityToFill.selector) {
            if (delta > 0 && !terminal) {
                (, uint128 shortDepth) = perp.physicalCloseCapacity();
                (uint256 unfilled,) = _unfilledClose(false, uint256(delta));
                if (uint256(delta) <= shortDepth && unfilled != 0) return;
            }
        } else {
            // Reductions and zero deltas need no extra capacity when the ledger covers open interest.
            if (!checkCapacity) return;
            if (
                selector != Errors.LongCloseCapacityExceeded.selector
                    && selector != Errors.ShortCloseCapacityExceeded.selector
            ) return;
        }
        unexpectedRevert = true;
        unexpectedRevertSelector = selector;
    }

    function _liquidateTakerPostconditions(
        bool success,
        bytes memory returnData,
        uint256 posId,
        uint128 amount
    )
        internal
    {
        _settleBandCheck(success);
        if (success) {
            _settleQuote(posId);
            _settleFunding();
            _syncAfterExit(posId);
            store.bumpSwap();
        } else {
            int256 base = perp.positions(posId).delta.amount0();
            uint256 size = uint256(base < 0 ? -base : base);
            if (amount != 0 && amount <= size) {
                _checkCloseFailure(
                    returnData, base > 0 ? -int256(uint256(amount)) : int256(uint256(amount)), amount == size, false
                );
            }
            _checkAllowedError(
                success,
                returnData,
                _withExtras(_perpWriteErrors(), Errors.NotLiquidatable.selector, Errors.HealthNotImproved.selector)
            );
        }
    }

    function _backstopTakerPostconditions(
        bool success,
        bytes memory returnData,
        uint256 posId,
        uint128 marginIn,
        address positionRecipient
    )
        internal
    {
        if (success) {
            _settleFunding();
            store.setExpectedOwner(posId, positionRecipient);
            store.recordUsdcIn(marginIn);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), Errors.NotLiquidatable.selector));
        }
    }

    function _donatePostconditions(bool success, bytes memory returnData, uint128 amount) internal {
        if (success) {
            store.recordUsdcIn(amount);
            store.addInsuranceIn(amount);
        } else {
            _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), Errors.DonationsRestricted.selector));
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
        _checkAllowedError(success, returnData, _withExtra(_perpWriteErrors(), Errors.AmountNotDecreased.selector));
    }
}
