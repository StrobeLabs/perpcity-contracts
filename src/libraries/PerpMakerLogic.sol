// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {IPerp} from "../interfaces/IPerp.sol";
import {INT_MIN_OPENING_MARGIN, MAX_TICK, MIN_OPENING_MARGIN, MIN_TICK, POOL_MANAGER} from "./Constants.sol";
import {Errors} from "./Errors.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {
    AdjustMakerParams,
    Capacity,
    Maker,
    MakerFunding,
    MoveMakerParams,
    OpenMakerParams,
    PerpStorage,
    PhysicalCapacity,
    Position,
    Snapshot
} from "./Structs.sol";

/// @title PerpMakerLogic
/// @notice Opens, adjusts, and moves maker liquidity ranges.
library PerpMakerLogic {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /// @dev Opens a maker range after checking liquidity, admission, and physical closing capacity.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param p The requested position action.
    /// @return posId The newly allocated position ID.
    function openMaker(PerpStorage storage s, PoolId poolId, OpenMakerParams calldata p)
        external
        returns (uint256 posId)
    {
        require(p.margin >= MIN_OPENING_MARGIN, Errors.MarginTooLow());
        require(p.tickLower >= MIN_TICK && p.tickUpper <= MAX_TICK, Errors.TicksOutOfBounds());
        require(p.liquidity != 0, Errors.ZeroLiquidity());
        posId = s.nextPosId++;

        Snapshot memory snap = PerpLogic.accrue(s, poolId);

        if (!_isTickInitialized(poolId, p.tickLower)) _initTick(s, p.tickLower, snap.tick);
        if (!_isTickInitialized(poolId, p.tickUpper)) _initTick(s, p.tickUpper, snap.tick);

        Delta delta = PerpAmmLogic.modifyLiquidity(posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        _checkMakerAmountLimits(p.liquidity.toInt128(), delta, p.maxAmt0In, p.maxAmt1In);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);

        (uint256 longX64, uint256 shortX64) = PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity);
        Capacity memory cap = Capacity({long: (longX64 >> 64).toUint128(), short: (shortX64 >> 64).toUint128()});
        _checkCapacityIncrement(cap);
        PerpLogic.updatePhysicalCapacity(s, longX64, shortX64, true);

        s.positions[posId] = Position({delta: delta, margin: p.margin, lastCumlFundingX96: s.cumls.fundingX96});
        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity.toInt128(), delta.amount0()
        );

        MakerFunding memory makerFunding = PerpLogic.makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick, sqrtPu);
        s.makers[posId] = Maker({
            tickLower: p.tickLower,
            tickUpper: p.tickUpper,
            liquidity: p.liquidity,
            lastLpFeeGrowthInsideX128: PerpLogic.lpFeeGrowthInside(s, p.tickLower, p.tickUpper, snap.tick),
            lastCumlFunding: makerFunding,
            lastFundingCorrectionX128: s.cumls.fundingCorrectionX128
        });

        (uint256 val, int256 pnl) =
            PerpLogic.valPnl(delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity, snap.markPrice);
        (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
        // There is no prior position to repair, so only the admission branch applies.
        PerpLogic.checkActionHealth({
            initMr: initMr,
            repairEligible: false,
            preEquity: 0,
            preVal: 0,
            postMargin: p.margin.toInt256(),
            postPnl: pnl,
            postVal: val
        });

        PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, true);
        PerpLogic.transferMargin(s, p.margin.toInt128(), address(this));
        emit IPerp.MakerOpened(
            posId,
            p.holder,
            p.tickLower,
            p.tickUpper,
            p.liquidity,
            delta,
            s.positions[posId].lastCumlFundingX96,
            makerFunding
        );
    }

    /// @dev Settles and adjusts maker liquidity or margin, converting residual perp exposure to a taker on full
    /// removal.
    ///
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param p The requested position action.
    /// @param owner The recorded position owner and payout authority.
    /// @return burn Whether the caller must clear the position owner.
    function adjustMaker(PerpStorage storage s, PoolId poolId, AdjustMakerParams calldata p, address owner)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Maker memory maker = s.makers[p.posId];

        Snapshot memory snap = PerpLogic.accrue(s, poolId);
        uint128 oldLiquidity = maker.liquidity;

        uint256 lpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = PerpLogic.makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        Delta delta = PerpAmmLogic.modifyLiquidity(p.posId, maker.tickLower, maker.tickUpper, p.liquidityDelta);
        _checkMakerAmountLimits(p.liquidityDelta, delta, p.amt0Limit, p.amt1Limit);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding =
            PerpLogic.makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick, sqrtPu);
        int256 funding = PerpLogic.makerFundingAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);

        int256 preSettledMargin = pos.margin.toInt256() + lpFees.toInt256() - funding;
        Delta oldDelta = pos.delta;

        pos.margin = (preSettledMargin + p.marginDelta).toUint256().toUint128();
        pos.delta = oldDelta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        maker.liquidity = (oldLiquidity.toInt128() + p.liquidityDelta).toUint256().toUint128();
        maker.lastCumlFunding = makerFunding;
        maker.lastFundingCorrectionX128 = s.cumls.fundingCorrectionX128;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;

        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta, delta.amount0()
        );

        if (p.liquidityDelta > 0) {
            (uint256 longX64, uint256 shortX64) =
                PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta.abs().toUint128());
            _checkCapacityIncrement(Capacity({long: (longX64 >> 64).toUint128(), short: (shortX64 >> 64).toUint128()}));
            PerpLogic.updatePhysicalCapacity(s, longX64, shortX64, true);
        } else if (p.liquidityDelta < 0) {
            uint128 removedLiquidity = p.liquidityDelta.abs().toUint128();
            (uint256 longX64, uint256 shortX64) =
                PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, removedLiquidity);
            PerpLogic.updatePhysicalCapacity(s, longX64, shortX64, false);
        }

        require(p.marginDelta >= 0 || pos.margin.toInt256() >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());
        PerpLogic.transferMargin(s, p.marginDelta, msg.sender);

        if (maker.liquidity != 0) {
            (uint256 preVal, int256 prePnl) =
                PerpLogic.valPnl(oldDelta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, oldLiquidity, snap.markPrice);
            (uint256 val, int256 pnl) =
                PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
            // A withdrawal is never a repair, and neither is adding liquidity. Both must meet the live
            // initial ratio. A liquidity reduction or a deposit with no withdrawal may repair.
            bool repairEligible = p.marginDelta >= 0 && p.liquidityDelta <= 0;
            PerpLogic.checkActionHealth({
                initMr: initMr,
                repairEligible: repairEligible,
                preEquity: preSettledMargin + prePnl,
                preVal: preVal,
                postMargin: pos.margin.toInt256(),
                postPnl: pnl,
                postVal: val
            });

            s.positions[p.posId] = pos;
            s.makers[p.posId] = maker;
            PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, p.liquidityDelta != 0);
            emit IPerp.MakerAdjusted(
                p.posId,
                owner,
                p.marginDelta,
                p.liquidityDelta,
                funding,
                lpFees,
                pos.delta,
                pos.margin,
                maker.liquidity,
                pos.lastCumlFundingX96,
                maker.lastCumlFunding
            );
        } else {
            deleteTicks(s, poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                // Conversions re-enter the taker book, so settled margin must meet the same opening
                // floor as openTaker; otherwise fee-eroded makers could mint sub-floor taker dust
                // that consumes OI capacity but is uneconomic to liquidate or backstop. The maker
                // can top up past the floor with a positive marginDelta in this same call.
                require(pos.margin >= MIN_OPENING_MARGIN, Errors.MarginTooLow());
                // The quote leg stays in the taker delta (as for any taker) so the health gate
                // values the full residual position; folding it into margin demanded quote
                // prepayment even when the perp leg left the position solvent. A conversion admits
                // a new taker position, so it is held to the same cash-backed admission equity as
                // a taker open: the residual inventory's unrealized profit cannot be its collateral.
                (uint256 val, int256 pnl) = PerpLogic.valPnl(pos.delta, snap.markPrice);
                int256 takerAdmissionEquity = PerpLogic.admissionEquity(pos.margin.toInt256(), pnl);
                (uint24 takerInitMr,,) = s.modules.marginRatios.takerMarginRatios();
                require(PerpLogic.isHealthy(takerAdmissionEquity, val, takerInitMr), Errors.MarginRatioTooLow());

                s.positions[p.posId] = pos;
                s.takers[p.posId] = PerpLogic.currentTaker(s, pos.delta.amount0());
                PerpLogic.updateOpenInterest(s, 0, pos.delta.amount0());
                PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, p.liquidityDelta != 0);
                emit IPerp.OpenInterestUpdated(s.oi);
                emit IPerp.MakerConverted(
                    p.posId,
                    owner,
                    p.marginDelta,
                    p.liquidityDelta,
                    funding,
                    lpFees,
                    pos.delta,
                    pos.margin,
                    0,
                    pos.lastCumlFundingX96,
                    MakerFunding(0, 0)
                );
            } else {
                int256 equity = pos.margin.toInt256() + pos.delta.amount1();
                require(equity >= 0, Errors.NegativeMargin());
                PerpLogic.transferMargin(s, -equity.toInt128(), msg.sender);
                burn = true;
                PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, p.liquidityDelta != 0);
                emit IPerp.MakerClosed(
                    p.posId,
                    owner,
                    p.marginDelta,
                    p.liquidityDelta,
                    funding,
                    lpFees,
                    pos.delta,
                    0,
                    0,
                    0,
                    MakerFunding(0, 0)
                );
                delete s.positions[p.posId];
            }

            delete s.makers[p.posId];
        }
    }

    /// @dev Rewrites `posId`'s maker ticks and liquidity without minting a new id. Final liquidity must be nonzero;
    /// convert/close is not taken mid-move. Physical capacity is checked on the net remove+add.
    ///
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param p The requested position action.
    /// @param owner The recorded position owner and payout authority.
    function moveMaker(PerpStorage storage s, PoolId poolId, MoveMakerParams calldata p, address owner) external {
        require(p.liquidity != 0, Errors.ZeroLiquidity());
        require(p.tickLower >= MIN_TICK && p.tickUpper <= MAX_TICK, Errors.TicksOutOfBounds());

        Position memory pos = s.positions[p.posId];
        Maker memory maker = s.makers[p.posId];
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
        MakerFunding memory oldMakerFunding = PerpLogic.makerCumlFunding(s, oldLower, oldUpper, snap.tick, oldSqrtPu);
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
        _checkMakerAmountLimits(-oldLiquidity.toInt128(), removeDelta, p.removeAmt0Min, p.removeAmt1Min);
        deleteTicks(s, poolId, oldLower, oldUpper);

        uint160 newSqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 newSqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);
        if (!_isTickInitialized(poolId, p.tickLower)) _initTick(s, p.tickLower, snap.tick);
        if (!_isTickInitialized(poolId, p.tickUpper)) _initTick(s, p.tickUpper, snap.tick);

        Delta addDelta = PerpAmmLogic.modifyLiquidity(p.posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        _checkMakerAmountLimits(p.liquidity.toInt128(), addDelta, p.addAmt0Max, p.addAmt1Max);

        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, p.liquidity.toInt128(), addDelta.amount0()
        );

        (uint256 removeLongX64, uint256 removeShortX64) =
            PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, oldSqrtPl, oldSqrtPu, oldLiquidity);
        (uint256 addLongX64, uint256 addShortX64) =
            PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, p.liquidity);
        _checkCapacityIncrement(
            Capacity({long: (addLongX64 >> 64).toUint128(), short: (addShortX64 >> 64).toUint128()})
        );
        _updatePhysicalCapacityNet(s, removeLongX64, removeShortX64, addLongX64, addShortX64, removedLastMaker);

        // Checkpoints are for the NEW range only — attaching old-range growth would mint unbacked margin.
        maker.tickLower = p.tickLower;
        maker.tickUpper = p.tickUpper;
        maker.liquidity = p.liquidity;
        maker.lastLpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, p.tickLower, p.tickUpper, snap.tick);
        maker.lastCumlFunding = PerpLogic.makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick, newSqrtPu);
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

    /// @dev Deletes funding and fee checkpoints for range boundaries no longer initialized in the pool.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param tickA The first tick to clean up.
    /// @param tickB The second tick to clean up.
    function deleteTicks(PerpStorage storage s, PoolId poolId, int24 tickA, int24 tickB) internal {
        if (!_isTickInitialized(poolId, tickA)) {
            delete s.ticks[tickA];
            emit IPerp.TickDeleted(tickA);
        }

        if (!_isTickInitialized(poolId, tickB)) {
            delete s.ticks[tickB];
            emit IPerp.TickDeleted(tickB);
        }
    }

    /// @dev Preserve the minimum whole-perp contribution required for liquidity additions.
    /// @param cap The closing-capacity contribution of the liquidity addition.
    function _checkCapacityIncrement(Capacity memory cap) private pure {
        require(cap.long != 0 || cap.short != 0, Errors.ZeroCapacity());
    }

    /// @dev Checks maximum amounts on liquidity additions and minimum amounts on removals.
    /// @param liqDelta The signed maker liquidity change.
    /// @param delta The signed perp and USD accounting balances.
    /// @param amt0Limit The bound on the absolute perp amount exchanged.
    /// @param amt1Limit The maximum USD paid on a buy or minimum USD received on a sell.
    function _checkMakerAmountLimits(int128 liqDelta, Delta delta, uint256 amt0Limit, uint256 amt1Limit) private pure {
        if (liqDelta > 0) {
            require(delta.amount1().abs() <= amt1Limit && delta.amount0().abs() <= amt0Limit, Errors.MaxAmtExceeded());
        } else if (liqDelta < 0) {
            require(delta.amount1().abs() >= amt1Limit && delta.amount0().abs() >= amt0Limit, Errors.MinAmtUnmet());
        }
    }

    /// @dev Initializes funding and fee outside-growth checkpoints for a newly used tick.
    /// @param s The market storage to update.
    /// @param tick The tick at which to query or checkpoint the pool.
    /// @param currentTick The pool's current tick.
    function _initTick(PerpStorage storage s, int24 tick, int24 currentTick) private {
        if (tick <= currentTick) {
            s.ticks[tick].cumlFundingOppX96 = s.cumls.fundingX96;
            s.ticks[tick].cumlFundingDivSqrtPOppX192 = s.cumls.fundingDivSqrtPX192;
            s.ticks[tick].lpFeeGrowthOutsideX128 = s.cumls.lpFeeGrowthGlobalX128;
        }

        emit IPerp.TickInitialized(tick, s.ticks[tick].cumlFundingOppX96, s.ticks[tick].cumlFundingDivSqrtPOppX192);
    }

    /// @dev Tests whether the pool tick has nonzero gross liquidity.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param tick The tick at which to query or checkpoint the pool.
    /// @return Whether the tick has nonzero gross pool liquidity.
    function _isTickInitialized(PoolId poolId, int24 tick) private view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    /// @dev Debits old maker geometry and credits new geometry, then checks OI coverage once. Used by moveMaker so
    /// a remove-then-add does not revert on intermediate coverage mid-move when intermediate coverage dips. Clear
    /// rotation residue if the removal emptied the maker book before replacement liquidity was added.
    ///
    /// @param s The market storage to update.
    /// @param removeLongX64 The old range's above-price perp contribution, scaled by 2^64.
    /// @param removeShortX64 The old range's below-price perp contribution, scaled by 2^64.
    /// @param addLongX64 The new range's above-price perp contribution, scaled by 2^64.
    /// @param addShortX64 The new range's below-price perp contribution, scaled by 2^64.
    /// @param removedLastMaker Whether removing the old range emptied the maker book.
    function _updatePhysicalCapacityNet(
        PerpStorage storage s,
        uint256 removeLongX64,
        uint256 removeShortX64,
        uint256 addLongX64,
        uint256 addShortX64,
        bool removedLastMaker
    ) private {
        PhysicalCapacity memory phys;
        if (!removedLastMaker) {
            phys = s.physicalCap;
            phys.longCloseX64 -= removeShortX64.min(phys.longCloseX64);
            phys.shortCloseX64 -= removeLongX64.min(phys.shortCloseX64);
        }
        phys.longCloseX64 += addShortX64;
        phys.shortCloseX64 += addLongX64;
        s.physicalCap = phys;

        PerpLogic.checkPhysicalCapacity(s.oi, phys);
        emit IPerp.PhysicalCapacityUpdated(phys);
    }
}
