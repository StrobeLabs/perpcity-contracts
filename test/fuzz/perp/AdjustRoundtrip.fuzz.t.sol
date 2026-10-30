// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { INT_Q96, MIN_OPENING_MARGIN, USDC } from "src/libraries/Constants.sol";
import { Capacity, FundingState, Maker, OpenMakerParams, PhysicalCapacity, Position } from "src/libraries/Structs.sol";

import { BaseFuzz } from "../BaseFuzz.sol";

contract AdjustRoundtripFuzzTest is BaseFuzz {
    using SafeTransferLib for address;

    /// @dev State read once a maker opens, which an add-then-remove roundtrip must restore.
    struct OpenedState {
        PhysicalCapacity rawPhysicalCapacity;
        Position position;
        Maker maker;
        FundingState funding;
        Capacity capacity;
        uint256 wallet;
        uint256 perpBalance;
        uint128 totalMargin;
    }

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
        {
            // The default range is worth less than 2 USD atoms per liquidity unit. Leave room for doubling liquidity.
            uint128 maxLiq = makerMargin / 4;
            if (maxLiq > 1e9) maxLiq = 1e9;
            liq = uint128(_bound(uint256(liq), 1e7, maxLiq));
        }
        addedLiq = uint128(_bound(uint256(addedLiq), 1e6, liq));

        OpenMakerParams memory params = maker2Params();
        params.margin = makerMargin;
        params.liquidity = liq;

        uint256 posId = openMaker(params);
        OpenedState memory opened = OpenedState({
            rawPhysicalCapacity: perp.rawPhysicalCapacity(),
            position: perp.positions(posId),
            maker: perp.makerDetails(posId),
            funding: perp.fundingState(),
            capacity: perp.capacity(),
            wallet: USDC.balanceOf(users.maker2),
            perpBalance: USDC.balanceOf(address(perp)),
            totalMargin: perp.solvencyState().totalMargin
        });
        (, uint160 sqrtPrice,,) = perp.poolState();
        BalanceDelta addition = addLiquidityDelta(params.tickLower, params.tickUpper, addedLiq, sqrtPrice);
        vm.prank(users.maker2);
        perp.adjustMaker(adjustMakerParams(posId, 0, int128(addedLiq)));
        BalanceDelta removal = removeLiquidityDelta(params.tickLower, params.tickUpper, addedLiq, sqrtPrice);
        BalanceDelta restoredDelta = opened.position.delta + addition + removal;
        vm.prank(users.maker2);
        perp.adjustMaker(adjustMakerParams(posId, 0, -int128(addedLiq)));

        assertEq(perp.makerDetails(posId).liquidity, liq, "liquidity must return to its starting value");
        Position memory restored = perp.positions(posId);
        assertEq(restored, Position(restoredDelta, makerMargin, 0));
        assertEq(perp.makerDetails(posId), opened.maker);
        opened.funding.baseX96 += int256(removal.amount0() + addition.amount0()) * INT_Q96;
        assertEq(perp.fundingState(), opened.funding, "inventory and liquidity restore; only rounded raw debt remains");
        assertEq(perp.capacity(), opened.capacity);
        assertEq(perp.rawPhysicalCapacity(), opened.rawPhysicalCapacity);
        assertEq(perp.solvencyState().totalMargin, opened.totalMargin);
        assertEq(USDC.balanceOf(users.maker2), opened.wallet);
        assertEq(USDC.balanceOf(address(perp)), opened.perpBalance);
        // Adding rounds debts up and removing rounds assets down, leaving at most one atom per token.
        assertApproxEqAbs(int256(restored.delta.amount0()), int256(opened.position.delta.amount0()), 1);
        assertApproxEqAbs(int256(restored.delta.amount1()), int256(opened.position.delta.amount1()), 1);
    }
}
