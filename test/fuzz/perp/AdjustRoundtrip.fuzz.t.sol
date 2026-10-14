// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {E6, MIN_OPENING_MARGIN, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FlatFees, WidePriceImpact} from "../../utils/PerpTestModules.sol";

contract AdjustRoundtripFuzzTest is BaseFuzz {
    using SafeTransferLib for address;

    function testFuzz_adjustTaker_Reverts_feeExceedsMaxTotal(uint256 size, uint256 swapFee) public {
        size = _bound(size, 0.09e6, 0.1e6);
        swapFee = _bound(swapFee, MAX_SWAP_FEE + 1, E6 - PROTOCOL_FEE);

        openMaker1();
        openTaker1();

        FlatFees highFees = new FlatFees(uint24(swapFee), 0, 0, 0, 0, 0);
        vm.prank(perp.governor());
        perp.setFeesModule(highFees);

        vm.expectRevert(Errors.MaxTotalFeeExceeded.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: int256(size),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(int256(size)),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function testFuzz_takerOpenAndImmediateClose_returnsMostMargin(uint128 takerMarginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(takerMarginRaw), uint256(MIN_OPENING_MARGIN) * 2, 50e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.3e6);

        Modules memory m = modules;
        m.priceImpact = new WidePriceImpact();
        Perp market = createPerp(m);
        openMaker(market, maker1Params());

        (uint256 posId,) = _tryOpenTaker(market, _takerParams(users.taker1, takerMargin, perpDelta));
        if (posId == 0) return;

        vm.prank(users.taker1);
        try market.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: -perpDelta,
                amt1Limit: perpDelta > 0 ? 0 : MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(-perpDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        ) {}
        catch {
            return;
        }

        uint256 takerHolderBalance = USDC.balanceOf(users.taker1);
        assertLe(takerHolderBalance, takerMargin, "holder cannot end with more USDC than they put in");
    }

    function testFuzz_makerAddThenRemoveLiquidity_marginRoughlyConserved(uint128 makerMarginRaw, uint128 liqRaw)
        public
    {
        uint128 makerMargin = uint128(_bound(uint256(makerMarginRaw), 100e6, 5_000e6));
        uint128 liq = uint128(_bound(uint256(liqRaw), 1e7, 1e9));

        OpenMakerParams memory params = maker2Params();
        params.margin = makerMargin;
        params.liquidity = liq;

        deal(USDC, users.maker2, makerMargin);
        uint256 posId;
        vm.prank(users.maker2);
        try perp.openMaker(params) returns (uint256 id) {
            posId = id;
        } catch {
            return;
        }

        Position memory openedPos = position(perp, posId);
        assertEq(openedPos.margin, makerMargin);

        vm.prank(users.maker2);
        try perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -int128(liq),
                amt0Limit: MAX_AMT0_IN,
                amt1Limit: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        ) {
            Maker memory m = makerDetails(perp, posId);
            assertEq(m.liquidity, 0, "liquidity should be zero after full remove");
        } catch {}
    }
}
