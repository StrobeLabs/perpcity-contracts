// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FlatFees} from "./PerpTestModules.sol";
import {Base} from "../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {PerpFundingLogic} from "src/libraries/PerpFundingLogic.sol";

abstract contract LpFeeGrowthTestBase is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    /// @dev Initialized maker boundary a few tick spacings above the default index tick (39122).
    int24 internal constant BOUNDARY_TICK = 39300;
    uint128 internal constant FULL_FEE_TAKER_MARGIN = 100e6;

    uint128 internal constant REPLAY_TAKER_MARGIN = 200e6;
    int24 internal constant REPLAY_SHARED_TICK = 39300;
    /// @dev Buy depth held back from the capacity ledger: V4 rounding leaves the executable depth a few atoms below.
    uint256 internal constant REPLAY_BUY_DUST = 1000;
    int24[3] internal replayLowers = [int24(38700), 39300, 36870];
    int24[3] internal replayUppers = [int24(39300), 39540, 40950];
    uint128[3] internal replayLiquidities = [uint128(335e6), 335e6, 70e6];
    int24[5] internal replayTicks = [int24(36870), 38700, 39300, 39540, 40950];
    uint256[3] internal replayMakers;
    uint256 internal replayCharged;
    uint256 internal replaySwaps;

    function createFullLpFeeMarket() internal {
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        Modules memory m = modules;
        m.fees = new FlatFees(0, 0, E6, 0, 0, 0);
        perp = createPerp(m);
    }

    /// @dev Opens a taker on the 100% LP-fee market and asserts the fee taken from its margin equals the token1 the
    /// pool moved, i.e. the replayed segment bases sum to |amount1|. Returns the post-swap pool tick.
    function openTakerAssertingLpFeeBase(address holder, int256 perpDelta, string memory label)
        internal
        returns (int24 tick)
    {
        Position memory taker = position(perp, openTakerFor(holder, FULL_FEE_TAKER_MARGIN, perpDelta));
        assertEq(FULL_FEE_TAKER_MARGIN - taker.margin, taker.delta.amount1().abs(), label);
        (tick,,,) = perp.poolState();
    }

    function openMakerFor(address holder, uint128 margin, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 posId)
    {
        posId = openMaker(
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
        );
    }

    function openTakerFor(address holder, uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        posId = openTaker(
            OpenTakerParams({
                holder: holder,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFeeAtIndex(perpDelta, MAX_DEFAULT_SWAP_INDEX, E6),
                deadline: EXPIRE_AFTER
            })
        );
    }

    function collectMakerFees(uint256 posId, address holder) internal {
        vm.prank(holder);
        perp.adjustMaker(makerMarginParams(posId, 0));
    }

    /// @dev The LP fee is rounded up per replayed segment and the segment bases sum to the swap volume, so it is at
    /// least the fee on the whole volume and exceeds it by at most one atom per additional segment.
    function lpFeeChargedToTaker(Position memory taker, uint256 segments) internal view returns (uint256) {
        uint256 volume = taker.delta.amount1().abs();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(0, PricePair(0, 0), PricePair(0, 0));
        uint256 nonLpFees = volume.fullMulDivUp(creatorFee, E6) + volume.fullMulDivUp(insuranceFee, E6)
            + volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint256 lpFeeOnVolume = volume.fullMulDivUp(lpFee, E6);
        uint256 lpFeeCharged = TAKER_1_MARGIN - taker.margin - nonLpFees;

        assertGe(lpFeeCharged, lpFeeOnVolume);
        assertLe(lpFeeCharged, lpFeeOnVolume + segments - 1);
        return lpFeeCharged;
    }

    function setUpReplayMarket() internal {
        createFullLpFeeMarket();
        for (uint256 i; i < 3; ++i) {
            address maker = address(uint160(0xA0A0000 + i + 1));
            deal(USDC, maker, 400e6);
            vm.prank(maker);
            USDC.safeApprove(address(perp), 400e6);
            replayMakers[i] = openMakerFor(maker, 400e6, replayLowers[i], replayUppers[i], replayLiquidities[i]);
        }
    }

    function replayLandingDelta(bool up) internal view returns (int256) {
        (int24 tick, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        if (TickMath.getSqrtPriceAtTick(TickMath.getTickAtSqrtPrice(sqrtPrice)) == sqrtPrice) return 0;
        if (up) {
            for (uint256 i; i < 5; ++i) {
                if (replayTicks[i] > tick) {
                    uint160 target = TickMath.getSqrtPriceAtTick(replayTicks[i]);
                    return int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, target, liquidity, false));
                }
            }
        } else {
            for (uint256 i = 5; i > 0; --i) {
                uint160 target = TickMath.getSqrtPriceAtTick(replayTicks[i - 1]);
                if (target < sqrtPrice) {
                    return -int256(SqrtPriceMath.getAmount0Delta(target, sqrtPrice, liquidity, true));
                }
            }
        }
        return 0;
    }

    /// @dev Caps `perpDelta` at the pool depth in its direction that open interest closing that way does not already
    /// claim, which the physical-capacity check enforces, keeping `REPLAY_BUY_DUST` back on buys.
    function replayFillable(int256 perpDelta) internal view returns (int256) {
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        if (perpDelta > 0) {
            uint256 room = shortClose - oi.short;
            room = room > REPLAY_BUY_DUST ? room - REPLAY_BUY_DUST : 0;
            return int256(uint256(perpDelta).min(room));
        }
        return -int256(uint256(-perpDelta).min(longClose - oi.long));
    }

    function replaySwap(int256 perpDelta) internal {
        address opener = address(uint160(0xB0B0000 + ++replaySwaps));
        deal(USDC, opener, REPLAY_TAKER_MARGIN);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), REPLAY_TAKER_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: opener,
                margin: REPLAY_TAKER_MARGIN,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? type(uint256).max : 0,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
        Position memory taker = position(perp, posId);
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
