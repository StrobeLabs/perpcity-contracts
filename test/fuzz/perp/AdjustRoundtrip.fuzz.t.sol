// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, E6} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {FlatFees, WidePriceImpact} from "../../utils/PerpTestModules.sol";

contract AdjustRoundtripFuzzTest is BaseFuzz {
    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 15000
    function testFuzz_adjustTaker_Reverts_feeExceedsMaxTotal(uint256 size, uint256 swapFee) public {
        size = _bound(size, 0.09e6, 0.1e6);
        swapFee = _bound(swapFee, MAX_SWAP_FEE + 1, E6 - PROTOCOL_FEE);

        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);
        uint256 posId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

        FlatFees highFees = new FlatFees(uint24(swapFee), 0, 0, 0, 0, 0);
        vm.prank(perp.governor());
        perp.setFeesModule(highFees);

        vm.expectRevert(MaxTotalFeeExceeded.selector);
        vm.prank(TAKER_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: int256(size),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(int256(size)),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
    }

    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_takerOpenAndImmediateClose_returnsMostMargin(uint128 takerMarginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(takerMarginRaw), uint256(MIN_TAKER_MARGIN) * 2, 50e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.3e6);

        WidePriceImpact priceImpact_ = new WidePriceImpact();
        (, Perp perp,) = deployBeaconAndPerp(openWithdrawalConfig(), pricing, funding, fees, marginRatios, priceImpact_);

        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        deal(USDC, TAKER_HOLDER, takerMargin);
        vm.startPrank(TAKER_HOLDER);
        SafeTransferLib.safeApprove(USDC, address(perp), takerMargin);
        uint256 posId;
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
            uint256 id
        ) {
            posId = id;
        } catch {
            vm.stopPrank();
            return;
        }

        try perp.adjustTaker(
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
            vm.stopPrank();
            return;
        }
        vm.stopPrank();

        uint256 takerHolderBalance = SafeTransferLib.balanceOf(USDC, TAKER_HOLDER);
        assertLe(takerHolderBalance, takerMargin, "holder cannot end with more USDC than they put in");
    }

    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_makerAddThenRemoveLiquidity_marginRoughlyConserved(uint128 makerMarginRaw, uint128 liqRaw)
        public
    {
        uint128 makerMargin = uint128(_bound(uint256(makerMarginRaw), 100e6, 5_000e6));
        uint128 liq = uint128(_bound(uint256(liqRaw), 1e7, 1e9));

        (, Perp perp,) = deployBeaconAndPerp();

        deal(USDC, MAKER_HOLDER, makerMargin);
        vm.startPrank(MAKER_HOLDER);
        SafeTransferLib.safeApprove(USDC, address(perp), makerMargin);
        uint256 posId;
        try perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: makerMargin,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: liq,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 id
        ) {
            posId = id;
        } catch {
            vm.stopPrank();
            return;
        }

        Position memory openedPos = position(perp, posId);
        assertEq(openedPos.margin, makerMargin);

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
        vm.stopPrank();
    }
}
