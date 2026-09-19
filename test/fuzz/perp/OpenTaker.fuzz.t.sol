// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, E6} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";

contract OpenTakerFuzzTest is BaseFuzz {
    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 15000
    function testFuzz_openTaker_Reverts_feeExceedsMaxTotal(uint256 size, uint256 swapFee) public {
        size = _bound(size, 0.05e6, 0.3e6);
        swapFee = _bound(swapFee, MAX_SWAP_FEE + 1, E6 - PROTOCOL_FEE);

        FlatFees highFees = new FlatFees(uint24(swapFee), 0, 0, 0, 0, 0);
        (, Perp perp,) =
            deployBeaconAndPerp(openWithdrawalConfig(), pricing, funding, highFees, marginRatios, priceImpact);
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        OpenTakerParams memory params = OpenTakerParams({
            holder: TAKER_HOLDER,
            margin: TAKER_MARGIN,
            perpDelta: int256(size),
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(int256(size)),
            deadline: EXPIRE_AFTER
        });

        vm.expectRevert(MaxTotalFeeExceeded.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(params);
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_openTaker_marginIsBounded(uint128 takerMarginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(takerMarginRaw), uint256(MIN_TAKER_MARGIN), 100e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.5e6);

        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        deal(USDC, OPEN_TAKER_CALLER, takerMargin);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), takerMargin);

        try perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER,
                margin: takerMargin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 1,
                maxTotalFee: boundUSwapFee(perpDelta),
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 posId
        ) {
            Position memory pos = position(perp, posId);
            assertLe(pos.margin, takerMargin, "stored margin must not exceed input (fees deducted)");
            assertEq(perp.positionOwner(posId), TAKER_HOLDER, "position owner is taker holder");
            assertEq(pos.delta.amount0(), int128(perpDelta), "perpDelta should pass through");
        } catch (bytes memory reason) {
            bytes4 sel = _firstSelector(reason);
            assertTrue(_isExpectedOpenTakerRevert(sel), _selectorMessage(sel));
        }
        vm.stopPrank();
    }

    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 15000
    function testFuzz_openTaker_longShortSymmetry(uint256 sizeRaw) public {
        int256 size = int256(_bound(sizeRaw, 0.05e6, 0.3e6));

        (uint256 longMargin, bool longOk, bytes4 longSel) = _openTakerInFreshPerp(size);
        (uint256 shortMargin, bool shortOk, bytes4 shortSel) = _openTakerInFreshPerp(-size);

        if (!longOk) assertTrue(_isExpectedOpenTakerRevert(longSel), _selectorMessage(longSel));
        if (!shortOk) assertTrue(_isExpectedOpenTakerRevert(shortSel), _selectorMessage(shortSel));

        assertEq(longOk, shortOk, "asymmetric outcome for +/- size");
        if (!longOk) return;

        assertGt(longMargin, 0, "long margin must be positive after open");
        assertGt(shortMargin, 0, "short margin must be positive after open");
    }

    function _openTakerInFreshPerp(int256 size) internal returns (uint256 marginOut, bool ok, bytes4 sel) {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        address holder = size > 0 ? makeAddr("longH") : makeAddr("shortH");
        address caller = size > 0 ? makeAddr("longC") : makeAddr("shortC");
        deal(USDC, caller, TAKER_MARGIN);
        vm.startPrank(caller);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
        try perp.openTaker(
            OpenTakerParams({
                holder: holder,
                margin: TAKER_MARGIN,
                perpDelta: size,
                amt1Limit: size > 0 ? MAX_AMT1_IN : 1,
                maxTotalFee: boundUSwapFee(size),
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 posId
        ) {
            vm.stopPrank();
            marginOut = position(perp, posId).margin;
            ok = true;
        } catch (bytes memory reason) {
            vm.stopPrank();
            ok = false;
            sel = _firstSelector(reason);
        }
    }

    function _firstSelector(bytes memory reason) internal pure returns (bytes4 sel) {
        if (reason.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(reason, 32))
        }
    }

    function _isExpectedOpenTakerRevert(bytes4 sel) internal pure returns (bool) {
        return sel == MarginTooLow.selector || sel == ZeroDelta.selector || sel == MarginRatioTooLow.selector
            || sel == MinAmtUnmet.selector || sel == LongUtilizationExceeded.selector
            || sel == ShortUtilizationExceeded.selector || sel == PriceImpactTooHigh.selector
            || sel == InsufficientLiquidityToFill.selector;
    }

    function _selectorMessage(bytes4 sel) internal pure returns (string memory) {
        return string.concat("unexpected revert selector: 0x", _toHex(sel));
    }

    function _toHex(bytes4 sel) internal pure returns (string memory) {
        bytes memory chars = "0123456789abcdef";
        bytes memory out = new bytes(8);
        for (uint256 i = 0; i < 4; i++) {
            uint8 b = uint8(sel[i]);
            out[i * 2] = chars[b >> 4];
            out[i * 2 + 1] = chars[b & 0x0f];
        }
        return string(out);
    }
}
