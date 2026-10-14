// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "src/Perp.sol";
import {E6, MIN_OPENING_MARGIN, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";

contract OpenTakerFuzzTest is BaseFuzz {
    function testFuzz_openTaker_Reverts_feeExceedsMaxTotal(uint256 size, uint256 swapFee) public {
        size = _bound(size, 0.05e6, 0.3e6);
        swapFee = _bound(swapFee, MAX_SWAP_FEE + 1, E6 - PROTOCOL_FEE);

        Modules memory m = modules;
        m.fees = new FlatFees(uint24(swapFee), 0, 0, 0, 0, 0);
        Perp market = createPerp(m);
        openMaker(market, maker1Params());

        OpenTakerParams memory params = _takerParams(users.taker1, TAKER_1_MARGIN, int256(size));
        deal(USDC, users.taker1, TAKER_1_MARGIN);

        vm.expectRevert(Errors.MaxTotalFeeExceeded.selector);
        vm.prank(users.taker1);
        market.openTaker(params);
    }

    function testFuzz_openTaker_marginIsBounded(uint128 takerMarginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(takerMarginRaw), uint256(MIN_OPENING_MARGIN), 100e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.5e6);

        openMaker1();
        (uint256 posId, bytes4 sel) = _tryOpenTaker(perp, _takerParams(users.taker1, takerMargin, perpDelta));
        if (posId == 0) {
            assertTrue(_isExpectedOpenTakerRevert(sel), _selectorMessage(sel));
            return;
        }

        Position memory pos = position(perp, posId);
        assertLe(pos.margin, takerMargin, "stored margin must not exceed input (fees deducted)");
        assertEq(perp.positionOwner(posId), users.taker1, "position owner is taker holder");
        assertEq(pos.delta.amount0(), int128(perpDelta), "perpDelta should pass through");
    }

    function testFuzz_openTaker_longShortSymmetry(uint256 sizeRaw) public {
        int256 size = int256(_bound(sizeRaw, 0.05e6, 0.3e6));

        (uint256 longMargin, bool longOk, bytes4 longSel) = _openTakerInFreshPerp(users.taker1, size);
        (uint256 shortMargin, bool shortOk, bytes4 shortSel) = _openTakerInFreshPerp(users.taker2, -size);

        if (!longOk) assertTrue(_isExpectedOpenTakerRevert(longSel), _selectorMessage(longSel));
        if (!shortOk) assertTrue(_isExpectedOpenTakerRevert(shortSel), _selectorMessage(shortSel));

        assertEq(longOk, shortOk, "asymmetric outcome for +/- size");
        if (!longOk) return;

        assertGt(longMargin, 0, "long margin must be positive after open");
        assertGt(shortMargin, 0, "short margin must be positive after open");
    }

    function _openTakerInFreshPerp(address holder, int256 size)
        internal
        returns (uint256 marginOut, bool ok, bytes4 sel)
    {
        Perp market = createPerp(modules);
        openMaker(market, maker1Params());

        uint256 posId;
        (posId, sel) = _tryOpenTaker(market, _takerParams(holder, TAKER_1_MARGIN, size));
        ok = posId != 0;
        if (ok) marginOut = position(market, posId).margin;
    }

    function _isExpectedOpenTakerRevert(bytes4 sel) internal pure returns (bool) {
        return sel == Errors.MarginTooLow.selector || sel == Errors.ZeroDelta.selector
            || sel == Errors.MarginRatioTooLow.selector || sel == Errors.MinAmtUnmet.selector
            || sel == Errors.PriceImpactTooHigh.selector || sel == Errors.InsufficientLiquidityToFill.selector;
    }
}
