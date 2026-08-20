// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";

contract OpenMakerFuzzTest is BaseFuzz {
    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 60000
    function testFuzz_openMaker_succeedsOrKnownRevert(
        uint128 marginRaw,
        uint128 liquidityRaw,
        int24 tickLowerRaw,
        int24 tickUpperRaw,
        address holder
    ) public {
        vm.assume(holder != address(0));
        vm.assume(holder.code.length == 0);

        uint128 margin = _boundMargin(marginRaw);
        uint128 liquidity = _boundLiquidity(liquidityRaw);
        (int24 tickLower, int24 tickUpper) = _boundTickRange(tickLowerRaw, tickUpperRaw);

        (, Perp perp,) = deployBeaconAndPerp();

        deal(USDC, OPEN_MAKER_CALLER, margin);
        vm.startPrank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);

        try perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 posId
        ) {
            assertEq(perp.positionOwner(posId), holder, "position owner must be the holder");
            Position memory pos = position(perp, posId);
            assertEq(pos.margin, margin, "stored margin must equal input margin");
            assertEq(pos.lastCumlFundingX96, int256(0), "fresh position has zero cuml funding");
            Maker memory m = makerDetails(perp, posId);
            assertEq(m.tickLower, tickLower);
            assertEq(m.tickUpper, tickUpper);
            assertEq(m.liquidity, liquidity);
            assertLt(m.tickLower, m.tickUpper);
        } catch (bytes memory reason) {
            bytes4 sel = _firstSelector(reason);
            assertTrue(_isExpectedOpenMakerRevert(sel), _selectorMessage(sel));
        }
        vm.stopPrank();
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_openMaker_marginAccounting(uint128 marginRaw) public {
        uint128 margin = uint128(_bound(uint256(marginRaw), 200e6, 1_000_000e6));
        (, Perp perp,) = deployBeaconAndPerp();

        uint256 perpUsdcBefore = SafeTransferLib.balanceOf(USDC, address(perp));

        deal(USDC, OPEN_MAKER_CALLER, margin);
        vm.startPrank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: margin,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        uint256 perpUsdcAfter = SafeTransferLib.balanceOf(USDC, address(perp));
        assertEq(perpUsdcAfter - perpUsdcBefore, margin, "perp USDC must equal pulled margin");
        assertEq(SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER), 0, "caller balance drained to perp");
    }

    function _firstSelector(bytes memory reason) internal pure returns (bytes4 sel) {
        if (reason.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(reason, 32))
        }
    }

    function _isExpectedOpenMakerRevert(bytes4 sel) internal pure returns (bool) {
        return sel == MarginTooLow.selector || sel == TicksOutOfBounds.selector || sel == ZeroLiquidity.selector
            || sel == MarginRatioTooLow.selector || sel == MaxAmtExceeded.selector
            || sel == ShortUtilizationExceeded.selector || sel == LongUtilizationExceeded.selector
            || sel == ZeroCapacity.selector;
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
