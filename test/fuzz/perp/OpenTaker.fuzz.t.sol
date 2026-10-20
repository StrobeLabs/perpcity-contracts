// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {Perp} from "src/Perp.sol";
import {E6, MIN_OPENING_MARGIN, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";

contract OpenTakerFuzzTest is BaseFuzz {
    using SafeTransferLib for address;

    function testFuzz_openTaker_Reverts_FeeExceedsMaxTotal(uint256 size, uint256 swapFee) public {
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

    function testFuzz_openTaker_storesPositionAndDeductsFees(uint128 takerMargin, int256 perpDelta) public {
        // Up to 0.5 perps at $50, with at least $10 to cover fees, slippage and the 10% initial ratio.
        takerMargin = uint128(_bound(uint256(takerMargin), uint256(MIN_OPENING_MARGIN) * 2, 100e6));
        perpDelta = _boundPerpDelta(perpDelta, 0.5e6);

        openMaker1();
        uint256 posId = openTaker(_takerParams(users.taker1, takerMargin, perpDelta));

        Position memory pos = position(perp, posId);
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(0, PricePair(0, 0), PricePair(0, 0));
        assertEq(pos.margin, takerMargin - feeAmts(pos, creatorFee, insuranceFee, lpFee).totalFee);
        assertEq(perp.positionOwner(posId), users.taker1, "position owner is taker holder");
        assertEq(pos.delta.amount0(), int128(perpDelta), "perpDelta should pass through");
    }

    function testFuzz_openTaker_oppositePositionsTrackGrossOpenInterest(uint256 size) public {
        size = _bound(size, 0.05e6, 0.3e6);

        openMaker1();
        uint256 longId = openTaker(_takerParams(users.taker1, TAKER_1_MARGIN, int256(size)));
        uint256 shortId = openTaker(_takerParams(users.taker2, TAKER_2_MARGIN, -int256(size)));

        assertEq(perp.positions(longId).delta.amount0(), int256(size));
        assertEq(perp.positions(shortId).delta.amount0(), -int256(size));
        assertEq(perp.openInterest().long, uint256(size), "opposing positions must not net the long book");
        assertEq(perp.openInterest().short, uint256(size), "opposing positions must not net the short book");
    }

    function testFuzz_openTaker_Reverts_NetMarginTooLowAfterFees(int256 perpDelta) public {
        perpDelta = _boundPerpDelta(perpDelta, 0.5e6);
        openMaker1();
        OpenTakerParams memory params = _takerParams(users.taker1, MIN_OPENING_MARGIN, perpDelta);
        deal(USDC, users.taker1, params.margin);

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
        assertEq(USDC.balanceOf(users.taker1), params.margin, "rejected open must refund the deposit");
        assertEq(perp.nextPosId(), 2);
    }

    function testFuzz_openTaker_Reverts_MarginRatioTooLow(uint256 size, bool isLong) public {
        size = _bound(size, 1.2e6, 1.25e6);
        int256 perpDelta = isLong ? int256(size) : -int256(size);
        openMaker1();
        openMaker2();
        OpenTakerParams memory params = _takerParams(users.taker1, MIN_OPENING_MARGIN + 1e6, perpDelta);
        deal(USDC, users.taker1, params.margin);

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
        assertEq(perp.openInterest().long, 0);
        assertEq(perp.openInterest().short, 0);
        assertEq(USDC.balanceOf(users.taker1), params.margin);
    }
}
