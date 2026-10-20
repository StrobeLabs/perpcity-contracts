// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {E6, MIN_OPENING_MARGIN, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";

contract AdjustRoundtripFuzzTest is BaseFuzz {
    using SafeTransferLib for address;

    function testFuzz_adjustTaker_Reverts_FeeExceedsMaxTotal(uint256 size, uint256 swapFee) public {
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

    function testFuzz_takerOpenAndImmediateClose_returnsMostMargin(uint128 takerMargin, int256 perpDelta) public {
        takerMargin = uint128(_bound(uint256(takerMargin), uint256(MIN_OPENING_MARGIN) * 2, 50e6));
        perpDelta = _boundPerpDelta(perpDelta, 0.3e6);

        openMaker1();
        uint256 posId = openTaker(_takerParams(users.taker1, takerMargin, perpDelta));
        uint256 balanceAfterOpen = USDC.balanceOf(users.taker1);

        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: -perpDelta,
                amt1Limit: perpDelta > 0 ? 0 : MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(-perpDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        uint256 takerHolderBalance = USDC.balanceOf(users.taker1) - balanceAfterOpen;
        assertLe(takerHolderBalance, takerMargin, "holder cannot end with more USDC than they put in");
        // At most 0.3 perps at $50: the two 1.12% swap fees consume less than 5% of the $10 minimum margin.
        assertGe(takerHolderBalance, uint256(takerMargin) * 95 / 100, "roundtrip must return at least 95% of margin");
        assertEq(perp.positionOwner(posId), address(0), "position must close");
        assertEq(perp.openInterest().long, 0);
        assertEq(perp.openInterest().short, 0);
    }

    function testFuzz_makerAddThenRemoveLiquidity_restoresPosition(uint128 makerMargin, uint128 liq, uint128 addedLiq)
        public
    {
        makerMargin = uint128(_bound(uint256(makerMargin), 100e6, 5_000e6));
        // The default range is worth less than 2 USD atoms per liquidity unit. Leave room for doubling liquidity.
        uint128 maxLiq = makerMargin / 4;
        if (maxLiq > 1e9) maxLiq = 1e9;
        liq = uint128(_bound(uint256(liq), 1e7, maxLiq));
        addedLiq = uint128(_bound(uint256(addedLiq), 1e6, liq));

        OpenMakerParams memory params = maker2Params();
        params.margin = makerMargin;
        params.liquidity = liq;

        uint256 posId = openMaker(params);
        Position memory openedPos = position(perp, posId);

        vm.prank(users.maker2);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: int128(addedLiq),
                amt0Limit: MAX_AMT0_IN,
                amt1Limit: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(perp.makerDetails(posId).liquidity, liq + addedLiq);

        vm.prank(users.maker2);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -int128(addedLiq),
                amt0Limit: MIN_AMT0_OUT,
                amt1Limit: MIN_AMT1_OUT,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(perp.makerDetails(posId).liquidity, liq, "liquidity must return to its starting value");
        Position memory restored = position(perp, posId);
        assertEq(restored.margin, makerMargin, "liquidity changes must conserve USDC margin");
        // Adding rounds debts up and removing rounds assets down, leaving at most one atom per token.
        assertApproxEqAbs(int256(restored.delta.amount0()), int256(openedPos.delta.amount0()), 1);
        assertApproxEqAbs(int256(restored.delta.amount1()), int256(openedPos.delta.amount1()), 1);
    }
}
