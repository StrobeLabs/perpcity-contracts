// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { E6 } from "src/libraries/Constants.sol";
import { PerpFundingLogic } from "src/libraries/PerpFundingLogic.sol";
import { Modules, Position, PricePair } from "src/libraries/Structs.sol";

import { Base } from "../Base.sol";
import { FlatFees } from "../mocks/Fees.sol";

/// @notice LP-fee fixtures shared by the unit and fuzz suites: maker fee collection, the fee a taker paid, and the
/// swap replay over three makers on a 100% LP-fee market.
abstract contract LpFeeGrowthTestBase is Base {
    using FixedPointMathLib for *;

    /// @dev Initialized maker boundary a few tick spacings above the default index tick (39122).
    int24 internal constant BOUNDARY_TICK = 39_300;
    /// @dev Margin of every maker these suites open.
    uint128 internal constant MAKER_MARGIN = 400e6;
    uint128 internal constant REPLAY_TAKER_MARGIN = 200e6;

    // replay makers: maker 1's range split at BOUNDARY_TICK, both halves held by maker1, and maker 2's range
    int24[3] internal replayLowers = [MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_2_TICK_LOWER];
    int24[3] internal replayUppers = [BOUNDARY_TICK, MAKER_1_TICK_UPPER, MAKER_2_TICK_UPPER];
    uint128[3] internal replayLiquidities = [MAKER_1_LIQUIDITY, MAKER_1_LIQUIDITY, MAKER_2_LIQUIDITY];
    uint256[3] internal replayMakers;
    uint256 internal replayCharged;
    uint256 internal replaySwaps;

    /// @dev Replaces the default market with one charging only a 100% LP fee, and zeroes the protocol fee.
    function createFullLpFeePerp() internal {
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        Modules memory m = modules;
        m.fees = new FlatFees(0, 0, E6, 0, 0, 0);
        vm.label(address(m.fees), "FullLpFees");
        perp = createPerp(m);
    }

    /// @dev Opens a taker with a fee cap that covers a 100% fee up to the $55 index.
    function openTakerFor(address holder, uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        return openTaker(
            takerParams(holder, margin, perpDelta, boundUSwapFeeAtIndex(perpDelta, MAX_DEFAULT_SWAP_INDEX, E6))
        );
    }

    /// @dev A zero-margin adjustment settles the maker's pending LP fees into its margin.
    function collectMakerFees(uint256 posId, address holder) internal {
        vm.prank(holder);
        perp.adjustMaker(makerMarginParams(posId, 0));
    }

    /// @dev The LP fee is rounded up per replayed segment and the segment bases sum to the swap volume, so it is at
    /// least the fee on the whole volume and exceeds it by at most one atom per additional segment.
    function lpFeeChargedToTaker(
        Position memory taker,
        uint128 margin,
        uint256 segments
    )
        internal
        view
        returns (uint256)
    {
        uint256 volume = taker.delta.amount1().abs();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(0, PricePair(0, 0), PricePair(0, 0));
        uint256 nonLpFees = volume.fullMulDivUp(creatorFee, E6) + volume.fullMulDivUp(insuranceFee, E6)
            + volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint256 lpFeeOnVolume = volume.fullMulDivUp(lpFee, E6);
        uint256 lpFeeCharged = margin - taker.margin - nonLpFees;

        assertGe(lpFeeCharged, lpFeeOnVolume);
        assertLe(lpFeeCharged, lpFeeOnVolume + segments - 1);
        return lpFeeCharged;
    }

    function setUpReplayPerp() internal {
        createFullLpFeePerp();
        address[3] memory holders = [users.maker1, users.maker1, users.maker2];
        for (uint256 i; i < 3; ++i) {
            replayMakers[i] = openMaker(
                makerParams(holders[i], MAKER_MARGIN, replayLowers[i], replayUppers[i], replayLiquidities[i])
            );
        }
    }

    /// @dev Opens a taker1 long or a taker2 short and asserts its LP fee base equals the quote volume the pool moved.
    function replaySwap(int256 perpDelta) internal {
        ++replaySwaps;
        address holder = perpDelta > 0 ? users.taker1 : users.taker2;
        uint256 posId = openTaker(takerParams(holder, REPLAY_TAKER_MARGIN, perpDelta, type(uint256).max));
        Position memory taker = perp.positions(posId);
        uint256 charged = REPLAY_TAKER_MARGIN - taker.margin;
        assertEq(charged, taker.delta.amount1().abs(), "LP fee base must equal pool quote volume");
        replayCharged += charged;
    }

    function assertReplayInventory() internal view {
        (, uint160 sqrtPrice,,) = perp.poolState();
        int256 expected;
        for (uint256 i; i < 3; ++i) {
            expected += int256(uint256(replayLiquidities[i]))
            * PerpFundingLogic.inventoryPerLiquidityX96(
                sqrtPrice, TickMath.getSqrtPriceAtTick(replayLowers[i]), TickMath.getSqrtPriceAtTick(replayUppers[i])
            );
        }
        assertEq(perp.fundingState().inventoryX96, expected, "global inventory must equal the sum of maker inventories");
    }

    function assertReplayFeesConserved() internal view {
        uint256 owed;
        for (uint256 i; i < 3; ++i) {
            owed += perp.previewPosition(replayMakers[i]).pendingLpFees;
        }
        assertLe(owed, replayCharged, "makers are owed more LP fees than takers paid");
        assertLe(replayCharged - owed, 12 * (replaySwaps + 3), "LP fee leakage beyond rounding dust");
    }
}
