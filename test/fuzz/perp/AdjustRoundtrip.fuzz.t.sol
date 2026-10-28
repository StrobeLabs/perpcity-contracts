// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { INT_Q96, MIN_OPENING_MARGIN, USDC } from "src/libraries/Constants.sol";
import { Capacity, FundingState, Maker, OpenMakerParams, PhysicalCapacity, Position } from "src/libraries/Structs.sol";

import { PerpMock } from "../../mocks/PerpMock.sol";
import { BaseFuzz } from "../BaseFuzz.sol";

contract AdjustRoundtripFuzzTest is BaseFuzz {
    using SafeTransferLib for address;

    // Happy paths

    function testFuzz_adjustTaker_ImmediateCloseReturnsMostMargin(uint128 takerMargin, int256 perpDelta) public {
        takerMargin = uint128(_bound(uint256(takerMargin), uint256(MIN_OPENING_MARGIN) * 2, 50e6));
        perpDelta = _boundPerpDelta(perpDelta, 0.3e6);

        openMaker1();
        uint256 posId = openTaker(takerParams(users.taker1, takerMargin, perpDelta));
        uint256 balanceAfterOpen = USDC.balanceOf(users.taker1);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posId, 0, -perpDelta));

        uint256 takerHolderBalance = USDC.balanceOf(users.taker1) - balanceAfterOpen;
        assertLe(takerHolderBalance, takerMargin, "holder cannot end with more USDC than they put in");
        // At most 0.3 perps at $50: the two 1.12% swap fees consume less than 5% of the $10 minimum margin.
        assertGe(takerHolderBalance, uint256(takerMargin) * 95 / 100, "roundtrip must return at least 95% of margin");
    }

    function testFuzz_adjustMaker_AddThenRemoveLiquidityRestoresPosition(
        uint128 makerMargin,
        uint128 liq,
        uint128 addedLiq
    )
        public
    {
        makerMargin = uint128(_bound(uint256(makerMargin), 100e6, 5000e6));
        // The default range is worth less than 2 USD atoms per liquidity unit. Leave room for doubling liquidity.
        uint128 maxLiq = makerMargin / 4;
        if (maxLiq > 1e9) maxLiq = 1e9;
        liq = uint128(_bound(uint256(liq), 1e7, maxLiq));
        addedLiq = uint128(_bound(uint256(addedLiq), 1e6, liq));

        OpenMakerParams memory params = maker2Params();
        params.margin = makerMargin;
        params.liquidity = liq;

        PerpMock perpMock = upgradeToPerpMock(perp);
        uint256 posId = openMaker(params);
        PhysicalCapacity memory rawBefore = perpMock.rawPhysicalCapacity();
        Position memory openedPos = perp.positions(posId);
        Maker memory openedMaker = perp.makerDetails(posId);
        FundingState memory funding = perp.fundingState();
        Capacity memory cap = perp.capacity();
        uint256 wallet = USDC.balanceOf(users.maker2);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        uint128 total = perp.solvencyState().totalMargin;
        (, uint160 sqrtPrice,,) = perp.poolState();
        BalanceDelta addition = addLiquidityDelta(params.tickLower, params.tickUpper, addedLiq, sqrtPrice);
        BalanceDelta addedDelta = openedPos.delta + addition;
        vm.prank(users.maker2);
        perp.adjustMaker(adjustMakerParams(posId, 0, int128(addedLiq)));
        BalanceDelta removal = removeLiquidityDelta(params.tickLower, params.tickUpper, addedLiq, sqrtPrice);
        BalanceDelta restoredDelta = addedDelta + removal;
        vm.prank(users.maker2);
        perp.adjustMaker(adjustMakerParams(posId, 0, -int128(addedLiq)));

        assertEq(perp.makerDetails(posId).liquidity, liq, "liquidity must return to its starting value");
        Position memory restored = perp.positions(posId);
        assertEq(abi.encode(restored), abi.encode(Position(restoredDelta, makerMargin, 0)));
        assertEq(abi.encode(perp.makerDetails(posId)), abi.encode(openedMaker));
        funding.baseX96 += int256(removal.amount0() + addition.amount0()) * INT_Q96;
        assertEq(
            abi.encode(perp.fundingState()),
            abi.encode(funding),
            "inventory and liquidity restore; only rounded raw debt remains"
        );
        assertEq(abi.encode(perp.capacity()), abi.encode(cap));
        assertEq(abi.encode(perpMock.rawPhysicalCapacity()), abi.encode(rawBefore));
        assertEq(perp.solvencyState().totalMargin, total);
        assertEq(USDC.balanceOf(users.maker2), wallet);
        assertEq(USDC.balanceOf(address(perp)), perpBalance);
        // Adding rounds debts up and removing rounds assets down, leaving at most one atom per token.
        assertApproxEqAbs(int256(restored.delta.amount0()), int256(openedPos.delta.amount0()), 1);
        assertApproxEqAbs(int256(restored.delta.amount1()), int256(openedPos.delta.amount1()), 1);
    }
}
