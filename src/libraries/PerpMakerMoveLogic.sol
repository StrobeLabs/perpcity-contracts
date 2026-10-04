// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "../interfaces/IPerp.sol";
import {Errors} from "./Errors.sol";
import {INT_MIN_OPENING_MARGIN, MAX_TICK, MIN_TICK} from "./Constants.sol";
import {Capacity, Maker, MakerFunding, MoveMakerParams, PerpStorage, Position, Snapshot} from "./Structs.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Atomic maker range rewrite, split from PerpLogic to stay under the EIP-170 size limit.
/// Settles the old range once, rewrites pool liquidity and funding geometry, and never converts mid-move.
library PerpMakerMoveLogic {
    using SafeCastLib for *;

    /// @dev Rewrites `posId`'s maker ticks and liquidity without minting a new id. Final liquidity must be
    /// nonzero; convert/close is not taken mid-move. Physical capacity is checked on the net remove+add.
    function moveMaker(PerpStorage storage s, PoolId poolId, MoveMakerParams calldata p, address owner) external {
        require(p.liquidity != 0, Errors.ZeroLiquidity());
        require(p.tickLower >= MIN_TICK && p.tickUpper <= MAX_TICK, Errors.TicksOutOfBounds());

        Position memory pos = s.positions[p.posId];
        Maker memory maker = s.makers[p.posId];
        require(maker.liquidity != 0, Errors.NonMakerPosition());
        require(p.tickLower != maker.tickLower || p.tickUpper != maker.tickUpper, Errors.IdenticalTicks());

        (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
        Snapshot memory snap = PerpLogic.accrue(s, poolId);

        uint128 oldLiquidity = maker.liquidity;
        int24 oldLower = maker.tickLower;
        int24 oldUpper = maker.tickUpper;
        uint160 oldSqrtPl = TickMath.getSqrtPriceAtTick(oldLower);
        uint160 oldSqrtPu = TickMath.getSqrtPriceAtTick(oldUpper);

        // Settle LP fees and maker funding against the OLD range only. Do not credit the checkpoint jump
        // onto the new range as earned fees.
        uint256 oldLpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, oldLower, oldUpper, snap.tick);
        uint256 lpFees = PerpLogic.makerLpFeesAccrued(maker, oldLpFeeGrowthInsideX128);
        MakerFunding memory oldMakerFunding = PerpLogic.makerCumlFunding(s, oldLower, oldUpper, snap.tick);
        int256 funding = PerpLogic.makerFundingAccrued(s, pos, maker, oldMakerFunding, oldSqrtPl, oldSqrtPu);

        int256 preSettledMargin = pos.margin.toInt256() + lpFees.toInt256() - funding;
        Delta oldDelta = pos.delta;

        pos.margin = (preSettledMargin + p.marginDelta).toUint256().toUint128();
        require(p.marginDelta >= 0 || pos.margin.toInt256() >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());
        PerpLogic.transferMargin(s, p.marginDelta, msg.sender);

        // Remove the old range, then book its raw pool delta and exact funding geometry. Never convert mid-move.
        Delta removeDelta = PerpAmmLogic.modifyLiquidity(p.posId, oldLower, oldUpper, -oldLiquidity.toInt128());
        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, oldSqrtPl, oldSqrtPu, -oldLiquidity.toInt128(), removeDelta.amount0()
        );
        bool removedLastMaker = s.fundingState.makerLiquidity == 0;
        PerpLogic.checkMakerAmountLimits(-oldLiquidity.toInt128(), removeDelta, p.removeAmt0Min, p.removeAmt1Min);
        PerpLogic.deleteTicks(s, poolId, oldLower, oldUpper);

        uint160 newSqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 newSqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);
        if (!PerpLogic.isTickInitialized(poolId, p.tickLower)) PerpLogic.initTick(s, p.tickLower, snap.tick);
        if (!PerpLogic.isTickInitialized(poolId, p.tickUpper)) PerpLogic.initTick(s, p.tickUpper, snap.tick);

        Delta addDelta = PerpAmmLogic.modifyLiquidity(p.posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        PerpLogic.checkMakerAmountLimits(p.liquidity.toInt128(), addDelta, p.addAmt0Max, p.addAmt1Max);

        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, p.liquidity.toInt128(), addDelta.amount0()
        );

        (uint256 removeLongX64, uint256 removeShortX64) =
            PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, oldSqrtPl, oldSqrtPu, oldLiquidity);
        (uint256 addLongX64, uint256 addShortX64) =
            PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, p.liquidity);
        PerpLogic.checkCapacityIncrement(
            Capacity({long: (addLongX64 >> 64).toUint128(), short: (addShortX64 >> 64).toUint128()})
        );
        PerpLogic.updatePhysicalCapacityNet(s, removeLongX64, removeShortX64, addLongX64, addShortX64, removedLastMaker);

        // Checkpoints are for the NEW range only — attaching old-range growth would mint unbacked margin.
        maker.tickLower = p.tickLower;
        maker.tickUpper = p.tickUpper;
        maker.liquidity = p.liquidity;
        maker.lastLpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, p.tickLower, p.tickUpper, snap.tick);
        maker.lastCumlFunding = PerpLogic.makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick);
        maker.lastFundingCorrectionX128 = s.cumls.fundingCorrectionX128;

        pos.delta = oldDelta + removeDelta + addDelta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        (uint256 val, int256 pnl) =
            PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, maker.liquidity, snap.markPrice);
        // Tick change is new maker exposure: same admission gate as openMaker.
        PerpLogic.checkActionHealth({
            initMr: initMr,
            repairEligible: false,
            preEquity: 0,
            preVal: 0,
            postMargin: pos.margin.toInt256(),
            postPnl: pnl,
            postVal: val
        });

        s.positions[p.posId] = pos;
        s.makers[p.posId] = maker;

        PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
        emit IPerp.MakerMoved(
            p.posId,
            owner,
            oldLower,
            oldUpper,
            p.tickLower,
            p.tickUpper,
            oldLiquidity,
            p.liquidity,
            p.marginDelta,
            funding,
            lpFees
        );
    }
}
