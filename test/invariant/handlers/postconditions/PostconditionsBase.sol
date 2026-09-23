// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {HandlerBase} from "../HandlerBase.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Perp} from "src/Perp.sol";
import {Errors} from "src/libraries/Errors.sol";

abstract contract PostconditionsBase is HandlerBase {
    uint256 private constant MAX_WRAP_DEPTH = 4;

    function _checkAllowedError(bool success, bytes memory returnData, bytes4[] memory allowed) internal {
        if (success) return;
        bytes memory inner = _unwrapRevert(returnData);
        if (inner.length < 4) {
            unexpectedRevert = true;
            return;
        }
        bytes4 sel = bytes4(inner);
        for (uint256 i = 0; i < allowed.length; i++) {
            if (sel == allowed[i]) return;
        }
        unexpectedRevert = true;
    }

    /// @dev PoolManager wraps unlock-callback failures as `WrappedError(target, selector, reason, details)`.
    /// Only the inner `reason` selector (or panic) is compared against the allowlist.
    function _unwrapRevert(bytes memory returnData) internal pure returns (bytes memory inner) {
        inner = returnData;
        for (uint256 depth = 0; depth < MAX_WRAP_DEPTH; depth++) {
            if (inner.length < 4 || bytes4(inner) != CustomRevert.WrappedError.selector) return inner;
            bytes memory payload = new bytes(inner.length - 4);
            for (uint256 i; i < payload.length; ++i) {
                payload[i] = inner[i + 4];
            }
            (,, bytes memory reason,) = abi.decode(payload, (address, bytes4, bytes, bytes));
            if (reason.length == 0) return inner;
            inner = reason;
        }
    }

    function _perpWriteErrors() internal pure returns (bytes4[] memory e) {
        e = new bytes4[](37);
        e[0] = Errors.StaleBeaconIndex.selector;
        e[1] = Errors.BeaconIndexUnreadable.selector;
        e[2] = Errors.PriceOutsideRange.selector;
        e[3] = Errors.TvlCapExceeded.selector;
        e[4] = Errors.MarginRatioTooLow.selector;
        e[5] = Errors.MarginTooLow.selector;
        e[6] = Errors.MarginTooHigh.selector;
        e[7] = Errors.ZeroCapacity.selector;
        e[8] = Errors.ZeroLiquidity.selector;
        e[9] = Errors.ZeroDelta.selector;
        e[10] = Errors.ZeroAmount.selector;
        e[11] = Errors.ZeroAddress.selector;
        e[12] = Errors.NegativeEquity.selector;
        e[13] = Errors.NegativeMargin.selector;
        e[14] = Errors.MaxAmtExceeded.selector;
        e[15] = Errors.MinAmtUnmet.selector;
        e[16] = Errors.InsufficientLiquidityToFill.selector;
        e[17] = Errors.PriceImpactTooHigh.selector;
        e[18] = Errors.TicksOutOfBounds.selector;
        e[19] = Errors.DeadlineExpired.selector;
        e[20] = Errors.UnauthorizedCaller.selector;
        e[21] = Errors.PositionDoesNotExist.selector;
        e[22] = Errors.NonMakerPosition.selector;
        e[23] = Errors.NonTakerPosition.selector;
        e[24] = SafeCastLib.Overflow.selector;
        e[25] = SafeTransferLib.TransferFailed.selector;
        e[26] = SafeTransferLib.TransferFromFailed.selector;
        e[27] = Pool.TickLiquidityOverflow.selector;
        e[28] = TickMath.InvalidTick.selector;
        e[29] = Pool.TicksMisordered.selector;
        e[30] = Pool.TickLowerOutOfBounds.selector;
        e[31] = Pool.TickUpperOutOfBounds.selector;
        e[32] = Errors.AggregateSwapFeesTooHigh.selector;
        e[33] = Errors.NoSystemFunds.selector;
        e[34] = Errors.LongCloseCapacityExceeded.selector;
        e[35] = Errors.ShortCloseCapacityExceeded.selector;
        e[36] = Errors.MaxTotalFeeExceeded.selector;
    }

    /// @dev Signs a beacon update and touches the market so a subsequent time warp does not stale the index.
    /// Nonce is always `verifier.lastNonce() + 1` so a failed `update` cannot desync the handler.
    function _pushIndex(uint256 newIndex) internal {
        uint256[] memory measurement = new uint256[](1);
        measurement[0] = newIndex;
        uint256 nonce = verifier.lastNonce() + 1;
        bytes32 digest = verifier.digest(measurement, nonce);
        (uint8 v, bytes32 r, bytes32 sig_s) = hevm.sign(OWNER_PK, digest);
        try beacon.update(abi.encodePacked(r, sig_s, v), abi.encode(measurement, nonce)) {}
        catch {
            return;
        }
        caller = actors.pick(0);
        (bool success, bytes memory returnData) = _call(address(perp), abi.encodeCall(Perp.touch, ()));
        _perpWritePostconditions(success, returnData);
    }

    /// @dev Push `newIndex`, wait for the EMA window to reprice funding, then wait `wait` so that
    /// interval accrues at the new rate. Each push restamps the beacon so warps stay inside latency.
    function _moveIndexAndAccrue(uint256 newIndex, uint256 wait) internal {
        _pushIndex(newIndex);
        hevm.warp(block.timestamp + 1 hours);
        _pushIndex(newIndex);
        if (wait == 0) return;
        hevm.warp(block.timestamp + wait);
        _pushIndex(newIndex);
    }

    function _perpWritePostconditions(bool success, bytes memory returnData) internal {
        _checkAllowedError(success, returnData, _perpWriteErrors());
    }

    function _withExtra(bytes4[] memory base, bytes4 extra) internal pure returns (bytes4[] memory e) {
        uint256 n = base.length;
        e = new bytes4[](n + 1);
        for (uint256 i = 0; i < n; i++) {
            e[i] = base[i];
        }
        e[n] = extra;
    }

    function _withExtras(bytes4[] memory base, bytes4 a, bytes4 b) internal pure returns (bytes4[] memory e) {
        uint256 n = base.length;
        e = new bytes4[](n + 2);
        for (uint256 i = 0; i < n; i++) {
            e[i] = base[i];
        }
        e[n] = a;
        e[n + 1] = b;
    }
}
