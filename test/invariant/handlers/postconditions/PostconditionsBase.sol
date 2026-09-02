// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {HandlerBase} from "../HandlerBase.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Perp} from "../../../../src/Perp.sol";
import "../../../../src/libraries/Errors.sol";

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
            bytes memory reason = _wrappedReason(inner);
            if (reason.length == 0) return inner;
            inner = reason;
        }
    }

    function _wrappedReason(bytes memory wrapped) internal pure returns (bytes memory reason) {
        // ABI layout after the 4-byte selector: target, selector, reason offset, details offset, ...
        if (wrapped.length < 4 + 0xa0) return reason;
        uint256 reasonOffset;
        assembly ("memory-safe") {
            reasonOffset := mload(add(wrapped, 100))
        }
        uint256 lengthIndex = 4 + reasonOffset;
        if (wrapped.length < lengthIndex + 32) return reason;
        uint256 reasonLen;
        assembly ("memory-safe") {
            reasonLen := mload(add(wrapped, add(36, reasonOffset)))
        }
        uint256 dataIndex = lengthIndex + 32;
        if (wrapped.length < dataIndex + reasonLen) return reason;
        reason = new bytes(reasonLen);
        for (uint256 i = 0; i < reasonLen; i++) {
            reason[i] = wrapped[dataIndex + i];
        }
    }

    function _perpWriteErrors() internal pure returns (bytes4[] memory e) {
        e = new bytes4[](36);
        e[0] = StaleBeaconIndex.selector;
        e[1] = BeaconIndexUnreadable.selector;
        e[2] = PriceOutsideRange.selector;
        e[3] = TvlCapExceeded.selector;
        e[4] = LongUtilizationExceeded.selector;
        e[5] = ShortUtilizationExceeded.selector;
        e[6] = MarginRatioTooLow.selector;
        e[7] = MarginTooLow.selector;
        e[8] = MarginTooHigh.selector;
        e[9] = ZeroCapacity.selector;
        e[10] = ZeroLiquidity.selector;
        e[11] = ZeroDelta.selector;
        e[12] = ZeroAmount.selector;
        e[13] = ZeroAddress.selector;
        e[14] = NegativeEquity.selector;
        e[15] = NegativeMargin.selector;
        e[16] = MaxAmtExceeded.selector;
        e[17] = MinAmtUnmet.selector;
        e[18] = InsufficientLiquidityToFill.selector;
        e[19] = PriceImpactTooHigh.selector;
        e[20] = TicksOutOfBounds.selector;
        e[21] = DeadlineExpired.selector;
        e[22] = UnauthorizedCaller.selector;
        e[23] = PositionDoesNotExist.selector;
        e[24] = NonMakerPosition.selector;
        e[25] = NonTakerPosition.selector;
        e[26] = SafeCastLib.Overflow.selector;
        e[27] = SafeTransferLib.TransferFailed.selector;
        e[28] = SafeTransferLib.TransferFromFailed.selector;
        e[29] = Pool.TickLiquidityOverflow.selector;
        e[30] = TickMath.InvalidTick.selector;
        e[31] = Pool.TicksMisordered.selector;
        e[32] = Pool.TickLowerOutOfBounds.selector;
        e[33] = Pool.TickUpperOutOfBounds.selector;
        e[34] = AggregateSwapFeesTooHigh.selector;
        e[35] = NoSystemFunds.selector;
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
        (bool success, bytes memory returnData) = _call(actors.pick(0), address(perp), abi.encodeCall(Perp.touch, ()));
        _checkAllowedError(success, returnData, _perpWriteErrors());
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
