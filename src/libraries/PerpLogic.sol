// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Constants.sol";
import {IPerp} from "../interfaces/IPerp.sol";
import {IProtocolFeeManager} from "../interfaces/IProtocolFeeManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

interface IPerpSelf {
    function perpCheckApprovedOrOwner(address operator, uint256 posId) external view returns (bool);
    function perpExists(uint256 posId) external view returns (bool);
    function perpMintPosition(address holder) external returns (uint256 posId);
    function perpBurnPosition(uint256 posId) external;
    function perpTransferPosition(address from, address to, uint256 posId) external;
    function ownerOf(uint256 posId) external view returns (address);
}

library PerpLogic {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;

    struct Env {
        IProtocolFeeManager protocolFeeManager;
        uint256 emaWindow;
        PoolId poolId;
        Currency currency0;
        Currency currency1;
    }

    struct PerpStorage {
        IPerp.Modules modules;
        uint256 nextPosId;
        mapping(uint256 => IPerp.Position) positions;
        mapping(uint256 => IPerp.MakerDetails) makerDetails;
        mapping(uint256 => IPerp.TakerDetails) takerDetails;
        IPerp.FeeFund feeFund;
        IPerp.SolvencyState solvencyState;
        IPerp.OpenInterest openInterest;
        IPerp.Capacity capacity;
        IPerp.PricePair emas;
        IPerp.Cumulatives cumulatives;
        IPerp.Rates rates;
        uint256 protocolFee;
        mapping(int24 => IPerp.TickInfo) ticks;
    }

    function openMaker(
        PerpStorage storage s,
        Env memory env,
        address holder,
        uint128 margin,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint256 maxAmt0In,
        uint256 maxAmt1In
    ) external returns (uint256 posId) {
        if (margin < MIN_OPENING_MARGIN) revert IPerp.MarginTooLow();
        if (liquidity == 0) revert IPerp.ZeroLiquidity();
        if (tickLower < MIN_TICK || tickUpper > MAX_TICK) revert IPerp.TicksOutOfBounds();

        posId = IPerpSelf(address(this)).perpMintPosition(holder);

        IPerp.Snapshot memory snap = accrue(s, env);
        refreshRatesAndEmas(s, env, snap.spots);

        if (!isTickInitialized(s, env, tickLower)) initTick(s, tickLower, snap.tick);
        if (!isTickInitialized(s, env, tickUpper)) initTick(s, tickUpper, snap.tick);

        (Delta delta,) = modifyLiq(posId, tickLower, tickUpper, liquidity.toInt128());
        checkMakerAmountLimits(liquidity.toInt128(), delta, maxAmt0In, maxAmt1In);

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(tickUpper);

        IPerp.Capacity memory cap = calcCapacity(snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, liquidity);
        updateCapacity(s, cap, true);

        (uint24 initMr, uint24 liqMr, uint24 backstopMr) = s.modules.marginRatios.makerMarginRatios();
        s.positions[posId] = IPerp.Position(delta, margin, liqMr, backstopMr, s.cumulatives.fundingX96);

        s.makerDetails[posId] = IPerp.MakerDetails({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            lastLongUtilEarningsX96: s.cumulatives.longUtilEarningsX96,
            lastShortUtilEarningsX96: s.cumulatives.shortUtilEarningsX96,
            capacity: cap,
            lastCumlFunding: cumlFunding(s, tickLower, tickUpper, snap.tick)
        });

        (uint256 val, int256 pnl) = valPnl(delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, liquidity, snap.markPrice);
        if (!isHealthy(margin.toInt256() + pnl, val, initMr)) revert IPerp.MarginRatioTooLow();

        transferMargin(s, margin.toInt128(), address(this));
        emit IPerp.MakerOpened();
    }

    function adjustMaker(
        PerpStorage storage s,
        Env memory env,
        uint256 posId,
        int128 marginDelta,
        int128 liquidityDelta,
        uint256 amt0Limit,
        uint256 amt1Limit
    ) external {
        if (!IPerpSelf(address(this)).perpCheckApprovedOrOwner(msg.sender, posId)) {
            revert IPerp.UnauthorizedCaller();
        }

        IPerp.Position memory pos = s.positions[posId];
        IPerp.MakerDetails memory maker = s.makerDetails[posId];
        if (maker.liquidity == 0) revert IPerp.NonMakerPosition();

        IPerp.Snapshot memory snap = accrue(s, env);

        (Delta delta, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, liquidityDelta);
        checkMakerAmountLimits(liquidityDelta, delta, amt0Limit, amt1Limit);

        int256 feesAccrued = makerFeesAccrued(s, maker, pos, snap.tick);
        pos.margin = (pos.margin.toInt256() + marginDelta + lpFees.toInt256() - feesAccrued).toUint256().toUint128();
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumulatives.fundingX96;

        maker.liquidity = (maker.liquidity.toInt128() + liquidityDelta).toUint256().toUint128();
        maker.lastLongUtilEarningsX96 = s.cumulatives.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumulatives.shortUtilEarningsX96;
        maker.lastCumlFunding = cumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        IPerp.Capacity memory cap =
            calcCapacity(snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, liquidityDelta.abs().toUint128());
        updateCapacity(s, cap, liquidityDelta > 0);

        if (pos.margin.toInt256() < INT_MIN_OPENING_MARGIN && marginDelta < 0) revert IPerp.MarginTooLow();
        transferMargin(s, marginDelta, IPerpSelf(address(this)).ownerOf(posId));

        if (maker.liquidity != 0) {
            (uint256 val, int256 pnl) =
                valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity, snap.markPrice);
            if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert IPerp.MarginRatioTooLow();

            s.positions[posId] = pos;
            s.makerDetails[posId] = maker;
            emit IPerp.MakerAdjusted();
        } else {
            if (pos.delta.amount0() != 0) {
                (uint256 val, int256 pnl) = valPnl(pos.delta, snap.markPrice);
                (, pos.liqMarginRatio, pos.backstopMarginRatio) = s.modules.marginRatios.makerMarginRatios();
                if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert IPerp.MarginRatioTooLow();
            }
            settleMaker(s, env, posId, pos, maker.tickLower, maker.tickUpper, pos.margin);
        }

        refreshRatesAndEmas(s, env, snap.spots);
    }

    function liquidateMaker(PerpStorage storage s, Env memory env, uint256 posId, address liquidationFeeRecipient)
        external
    {
        IPerp.Position memory pos = s.positions[posId];
        IPerp.MakerDetails memory maker = s.makerDetails[posId];
        if (maker.liquidity == 0) revert IPerp.NonMakerPosition();

        IPerp.Snapshot memory snap = accrue(s, env);

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        (uint256 val, int256 pnl) =
            valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity, snap.markPrice);
        int256 feesAccrued = makerFeesAccrued(s, maker, pos, snap.tick);
        int256 liqFeeAmt = val.fullMulDiv(s.modules.fees.liqFee(), E6).toInt256();

        (Delta delta, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, -maker.liquidity.toInt128());

        int256 netMargin = pos.margin.toInt256() + lpFees.toInt256() - feesAccrued - liqFeeAmt;
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumulatives.fundingX96;

        IPerp.Capacity memory cap = calcCapacity(snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity);
        updateCapacity(s, cap, false);

        if (isHealthy(netMargin + pnl, val, pos.liqMarginRatio)) revert IPerp.NotLiquidatable();

        if (netMargin < 0) {
            accountBadDebt(s, netMargin.abs());
            netMargin = 0;
        }
        settleMaker(s, env, posId, pos, maker.tickLower, maker.tickUpper, netMargin.toUint256());
        refreshRatesAndEmas(s, env, snap.spots);

        transferMargin(s, liqFeeAmt.toInt128(), liquidationFeeRecipient);
        emit IPerp.MakerLiquidated();
    }

    function backstopMaker(
        PerpStorage storage s,
        Env memory env,
        uint256 posId,
        uint128 marginIn,
        address positionRecipient
    ) external {
        IPerp.Position memory pos = s.positions[posId];
        IPerp.MakerDetails memory maker = s.makerDetails[posId];
        if (maker.liquidity == 0) revert IPerp.NonMakerPosition();

        IPerp.Snapshot memory snap = accrue(s, env);

        (, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, 0);
        int256 feesAccrued = makerFeesAccrued(s, maker, pos, snap.tick);

        pos.margin = (pos.margin.toInt256() - lpFees.toInt256() - feesAccrued).toUint256().toUint128();
        pos.lastCumlFundingX96 = s.cumulatives.fundingX96;

        maker.lastCumlFunding = cumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        maker.lastLongUtilEarningsX96 = s.cumulatives.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumulatives.shortUtilEarningsX96;

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        uint256 mark = markPrice(s, snap.spots, snap.emas);
        (uint256 val, int256 pnl) = valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity, mark);

        if (isHealthy(pos.margin.toInt256() + pnl, val, pos.backstopMarginRatio)) revert IPerp.NotLiquidatable();
        pos.margin = (pos.margin.toInt256() + marginIn.toInt256()).toUint256().toUint128();
        if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert IPerp.MarginRatioTooLow();

        s.positions[posId] = pos;
        s.makerDetails[posId] = maker;

        refreshRatesAndEmas(s, env, snap.spots);
        transferMargin(s, marginIn.toInt128(), address(this));
        IPerpSelf(address(this)).perpTransferPosition(IPerpSelf(address(this)).ownerOf(posId), positionRecipient, posId);
        emit IPerp.MakerBackstopped();
    }

    function openTaker(
        PerpStorage storage s,
        Env memory env,
        address holder,
        uint128 margin,
        int256 perpDelta,
        uint256 amt1Limit
    ) external returns (uint256 posId) {
        if (margin < MIN_OPENING_MARGIN) revert IPerp.MarginTooLow();
        if (perpDelta == 0) revert IPerp.ZeroDelta();

        posId = IPerpSelf(address(this)).perpMintPosition(holder);

        IPerp.Snapshot memory snap = accrue(s, env);

        IPerp.SwapResult memory sr = swap(s, env, perpDelta, snap);
        checkTakerAmountLimits(sr.delta, amt1Limit);

        updateOpenInterest(s, 0, sr.delta.amount0());
        IPerp.PricePair memory newSpots = IPerp.PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        refreshRatesAndEmas(s, env, newSpots);

        uint128 netMargin = (margin.toInt256() - sr.totalFeeAmt).toUint256().toUint128();
        (uint24 initMr, uint24 liquidationMr, uint24 backstopMr) = s.modules.marginRatios.takerMarginRatios();

        s.positions[posId] = IPerp.Position(sr.delta, netMargin, liquidationMr, backstopMr, s.cumulatives.fundingX96);
        s.takerDetails[posId] =
            IPerp.TakerDetails(s.cumulatives.longUtilPaymentsX96, s.cumulatives.shortUtilPaymentsX96);

        (uint256 val, int256 pnl) = valPnl(sr.delta, markPrice(s, newSpots, s.emas));
        if (!isHealthy(netMargin.toInt256() + pnl, val, initMr)) revert IPerp.MarginRatioTooLow();

        transferMargin(s, (netMargin + sr.lpFeeAmt).toInt128(), address(this));
        emit IPerp.TakerOpened();
    }

    function adjustTaker(
        PerpStorage storage s,
        Env memory env,
        uint256 posId,
        int128 marginDelta,
        int256 perpDelta,
        uint256 amt1Limit
    ) external {
        if (!IPerpSelf(address(this)).perpCheckApprovedOrOwner(msg.sender, posId)) {
            revert IPerp.UnauthorizedCaller();
        }
        if (s.makerDetails[posId].liquidity != 0) revert IPerp.NonTakerPosition();

        IPerp.Position memory pos = s.positions[posId];
        IPerp.TakerDetails memory taker = s.takerDetails[posId];

        IPerp.Snapshot memory snap = accrue(s, env);

        IPerp.SwapResult memory sr = swap(s, env, perpDelta, snap);
        checkTakerAmountLimits(sr.delta, amt1Limit);

        Delta netDelta = pos.delta + sr.delta;
        updateOpenInterest(s, pos.delta.amount0(), netDelta.amount0());
        IPerp.PricePair memory newSpots = IPerp.PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        refreshRatesAndEmas(s, env, newSpots);

        int256 accruedFees = takerFeesAccrued(s, taker, pos);
        int256 netMargin = pos.margin.toInt128() + marginDelta - accruedFees - sr.totalFeeAmt;

        pos.delta = netDelta;
        pos.lastCumlFundingX96 = s.cumulatives.fundingX96;
        taker = IPerp.TakerDetails(s.cumulatives.longUtilPaymentsX96, s.cumulatives.shortUtilPaymentsX96);

        if (marginDelta < 0 && netMargin < INT_MIN_OPENING_MARGIN) revert IPerp.MarginTooLow();
        transferMargin(s, marginDelta, IPerpSelf(address(this)).ownerOf(posId));

        if (pos.delta.amount0() != 0) {
            if (netMargin < 0) revert IPerp.NegativeMargin();
            pos.margin = netMargin.toUint256().toUint128();

            (uint256 val, int256 pnl) = valPnl(netDelta, markPrice(s, newSpots, s.emas));
            if (!isHealthy(netMargin + pnl, val, pos.liqMarginRatio)) revert IPerp.MarginRatioTooLow();

            s.positions[posId] = pos;
            s.takerDetails[posId] = taker;
            emit IPerp.TakerAdjusted();
        } else {
            int256 equity = pos.margin.toInt256() + netDelta.amount1();
            if (equity < 0) revert IPerp.NegativeEquity();
            closeTaker(s, posId, equity.toUint256());
            emit IPerp.TakerClosed();
        }
    }

    function liquidateTaker(PerpStorage storage s, Env memory env, uint256 posId, address liquidationFeeRecipient)
        external
    {
        if (!IPerpSelf(address(this)).perpExists(posId)) revert IPerp.PositionDoesNotExist();
        if (s.makerDetails[posId].liquidity != 0) revert IPerp.NonTakerPosition();

        IPerp.Position memory pos = s.positions[posId];
        IPerp.TakerDetails memory taker = s.takerDetails[posId];

        IPerp.Snapshot memory snap = accrue(s, env);
        IPerp.SwapResult memory sr = swap(s, env, -pos.delta.amount0(), snap);

        updateOpenInterest(s, pos.delta.amount0(), 0);
        IPerp.PricePair memory newSpots = IPerp.PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        refreshRatesAndEmas(s, env, newSpots);

        (uint256 val, int256 pnl) = valPnl(pos.delta, markPrice(s, newSpots, s.emas));
        int256 accruedFees = takerFeesAccrued(s, taker, pos);
        int256 liqFeeAmt = val.fullMulDiv(s.modules.fees.liqFee(), E6).toInt256();
        int256 netMargin = pos.margin.toInt128() - accruedFees - sr.totalFeeAmt - liqFeeAmt;

        if (isHealthy(netMargin + pnl, val, pos.liqMarginRatio)) revert IPerp.NotLiquidatable();

        Delta netDelta = pos.delta - sr.delta;
        int256 equity = netMargin + netDelta.amount1();
        if (equity < 0) {
            accountBadDebt(s, equity.abs());
            equity = 0;
        }
        closeTaker(s, posId, equity.toUint256());

        transferMargin(s, liqFeeAmt.toInt128(), liquidationFeeRecipient);
        emit IPerp.TakerLiquidated();
    }

    function backstopTaker(
        PerpStorage storage s,
        Env memory env,
        uint256 posId,
        uint128 marginIn,
        address positionRecipient
    ) external {
        if (!IPerpSelf(address(this)).perpExists(posId)) revert IPerp.PositionDoesNotExist();
        if (s.makerDetails[posId].liquidity != 0) revert IPerp.NonTakerPosition();

        IPerp.Position memory pos = s.positions[posId];
        IPerp.TakerDetails memory taker = s.takerDetails[posId];

        IPerp.Snapshot memory snap = accrue(s, env);

        int256 accruedFees = takerFeesAccrued(s, taker, pos);
        int256 netMargin = pos.margin.toInt256() - accruedFees;
        pos.lastCumlFundingX96 = s.cumulatives.fundingX96;
        taker = IPerp.TakerDetails(s.cumulatives.longUtilPaymentsX96, s.cumulatives.shortUtilPaymentsX96);

        (uint256 val, int256 pnl) = valPnl(pos.delta, markPrice(s, snap.spots, snap.emas));

        if (isHealthy(netMargin + pnl, val, pos.backstopMarginRatio)) revert IPerp.NotLiquidatable();
        pos.margin = (netMargin + marginIn.toInt256()).toUint256().toUint128();
        if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert IPerp.MarginRatioTooLow();

        s.positions[posId] = pos;
        s.takerDetails[posId] = taker;

        refreshRatesAndEmas(s, env, snap.spots);
        transferMargin(s, marginIn.toInt128(), address(this));
        IPerpSelf(address(this)).perpTransferPosition(IPerpSelf(address(this)).ownerOf(posId), positionRecipient, posId);
        emit IPerp.TakerBackstopped();
    }

    function touch(PerpStorage storage s, Env memory env) external {
        IPerp.Snapshot memory snap = accrue(s, env);
        refreshRatesAndEmas(s, env, snap.spots);
    }

    function syncProtocolFee(PerpStorage storage s, Env memory env) external {
        s.protocolFee = env.protocolFeeManager.protocolFee();
    }

    function donate(PerpStorage storage s, uint128 amount) external {
        s.feeFund.insurance += creditInsurance(s, amount).toUint80();
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
    }

    function accrue(PerpStorage storage s, Env memory env) internal returns (IPerp.Snapshot memory snap) {
        (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = state(env);
        snap.spots.index = s.modules.beacon.index().toUint128();

        IPerp.Rates memory lastRates = s.rates;
        uint256 dt = block.timestamp - lastRates.lastTouch;
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        snap.emas = calcEmas(s, env, snap.spots, dt);
        snap.markPrice = markPrice(s, snap.spots, snap.emas);

        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        s.cumulatives.fundingX96 += fundingAccrued;
        s.cumulatives.fundingDivSqrtPX96 += fundingAccrued.sFullMulDiv(INT_Q96, snap.sqrtAmmPrice, false);

        uint256 dtDaysMultMark = dtDays.fullMulDiv(snap.markPrice, Q96);
        uint256 longUtilFeesAccrued = lastRates.longUtilFeePerDay * dtDaysMultMark;
        uint256 shortUtilFeesAccrued = lastRates.shortUtilFeePerDay * dtDaysMultMark;

        s.cumulatives.longUtilPaymentsX96 += longUtilFeesAccrued;
        s.cumulatives.shortUtilPaymentsX96 += shortUtilFeesAccrued;

        IPerp.OpenInterest memory oi = s.openInterest;
        IPerp.Capacity memory cap = s.capacity;
        if (cap.long != 0) s.cumulatives.longUtilEarningsX96 += longUtilFeesAccrued.fullMulDiv(oi.long, cap.long);
        if (cap.short != 0) s.cumulatives.shortUtilEarningsX96 += shortUtilFeesAccrued.fullMulDiv(oi.short, cap.short);
    }

    function refreshRatesAndEmas(PerpStorage storage s, Env memory env, IPerp.PricePair memory newSpots) internal {
        IPerp.Rates memory newRates;
        uint256 dt = block.timestamp - newRates.lastTouch;
        newRates.lastTouch = block.timestamp.toUint40();

        IPerp.OpenInterest memory oi = s.openInterest;
        IPerp.Capacity memory cap = s.capacity;
        uint24 longUtil = cap.long == 0 ? type(uint24).max : oi.long.fullMulDiv(E6, cap.long).toUint24();
        uint24 shortUtil = cap.short == 0 ? type(uint24).max : oi.short.fullMulDiv(E6, cap.short).toUint24();

        (newRates.longUtilFeePerDay, newRates.shortUtilFeePerDay) = s.modules.fees.utilFees(longUtil, shortUtil);
        newRates.fundingPerDay =
            s.modules.funding.funding(newSpots.ammPrice, newSpots.index, s.emas.ammPrice, s.emas.index);
        s.rates = newRates;

        s.emas = calcEmas(s, env, newSpots, dt);
    }

    function calcEmas(PerpStorage storage s, Env memory env, IPerp.PricePair memory spotObs, uint256 dt)
        internal
        view
        returns (IPerp.PricePair memory currentEmas)
    {
        if (dt == 0) return s.emas;

        uint256 alpha = (-dt.divWad(env.emaWindow).toInt256()).expWad().toUint256();
        currentEmas.ammPrice = ((s.emas.ammPrice * alpha + spotObs.ammPrice * (WAD - alpha)) / WAD).toUint128();
        currentEmas.index = ((s.emas.index * alpha + spotObs.index * (WAD - alpha)) / WAD).toUint128();
    }

    function checkMakerAmountLimits(int128 liqDelta, Delta delta, uint256 amt0Limit, uint256 amt1Limit) internal pure {
        if (liqDelta > 0) {
            if (delta.amount1().abs() > amt1Limit || delta.amount0().abs() > amt0Limit) revert IPerp.MaxAmtExceeded();
        } else if (liqDelta < 0) {
            if (delta.amount1().abs() < amt1Limit || delta.amount0().abs() < amt0Limit) revert IPerp.MinAmtUnmet();
        }
    }

    function checkTakerAmountLimits(Delta delta, uint256 amt1Limit) internal pure {
        if (delta.amount0() > 0) if (delta.amount1().abs() > amt1Limit) revert IPerp.MaxAmtExceeded();
        else if (delta.amount0() < 0) if (delta.amount1().abs() < amt1Limit) revert IPerp.MinAmtUnmet();
    }

    function modifyLiq(uint256 posId, int24 tickLower, int24 tickUpper, int128 liquidityDelta)
        internal
        returns (Delta delta, uint256 lpFees)
    {
        LiqParams memory params = LiqParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(MODIFY_LIQUIDITY, abi.encode(params)));
        (Delta totalDelta, Delta feeDelta) = abi.decode(encodedDelta, (Delta, Delta));

        delta = totalDelta - feeDelta;
        lpFees = feeDelta.amount1().toUint256();
    }

    function swap(PerpStorage storage s, Env memory env, int256 perpDelta, IPerp.Snapshot memory snap)
        internal
        returns (IPerp.SwapResult memory sr)
    {
        bool zfo = perpDelta < 0;

        SwapParams memory params = SwapParams(zfo, perpDelta, zfo ? UNI_MIN_SQRT_PRICE : UNI_MAX_SQRT_PRICE);
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(SWAP, abi.encode(params)));
        sr.delta = abi.decode(encodedDelta, (Delta));

        if (sr.delta.amount0() != perpDelta) revert IPerp.InsufficientLiquidityToFill();

        int24 tick;
        uint160 sqrtAmmPrice;
        (tick, sqrtAmmPrice, sr.ammPrice) = state(env);

        crossTicks(s, env, snap.tick, tick, zfo);

        (uint256 sqrtMin, uint256 sqrtMax) = s.modules.priceImpact
            .sqrtPriceBounds(snap.spots.ammPrice, snap.spots.index, snap.emas.ammPrice, snap.emas.index);
        if (sqrtAmmPrice < sqrtMin || sqrtAmmPrice > sqrtMax) revert IPerp.PriceImpactTooHigh();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = s.modules.fees.fees();
        uint256 volume = sr.delta.amount1().abs();

        sr.lpFeeAmt = volume.fullMulDivUp(lpFee, E6);
        POOL_MANAGER.unlock(abi.encode(DONATE, abi.encode(sr.lpFeeAmt)));

        uint256 protocolFeeAmt = volume.fullMulDiv(s.protocolFee, E6);
        uint256 creatorFeeAmt = volume.fullMulDivUp(creatorFee, E6);
        uint256 insuranceFeeAmt = volume.fullMulDivUp(insuranceFee, E6);

        IPerp.FeeFund memory feeFund = s.feeFund;
        feeFund.protocolFees += socializeLoss(s, protocolFeeAmt).toUint80();
        feeFund.creatorFees += socializeLoss(s, creatorFeeAmt).toUint80();
        feeFund.insurance += creditInsurance(s, insuranceFeeAmt).toUint80();
        s.feeFund = feeFund;

        sr.totalFeeAmt = (sr.lpFeeAmt + protocolFeeAmt + creatorFeeAmt + insuranceFeeAmt).toInt256();
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        if (posVal == 0) revert IPerp.PositionValueTooLow();
        uint256 marginRatio = equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal);
        return marginRatio >= refMr;
    }

    function calcCapacity(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        internal
        pure
        returns (IPerp.Capacity memory cap)
    {
        if (liquidity == 0) return cap;

        if (sqrtAmmPrice <= sqrtPriceLower) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtAmmPrice, sqrtPriceUpper, liquidity).toUint128();
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtAmmPrice, liquidity).toUint128();
        } else {
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        }
    }

    function checkUtilization(IPerp.OpenInterest memory oi, IPerp.Capacity memory cap) internal pure {
        if (oi.long > cap.long) revert IPerp.LongUtilizationExceeded();
        if (oi.short > cap.short) revert IPerp.ShortUtilizationExceeded();
    }

    function updateOpenInterest(PerpStorage storage s, int128 oldPerpDelta, int128 newPerpDelta) internal {
        IPerp.OpenInterest memory oi = s.openInterest;

        if (oldPerpDelta > 0) oi.long -= oldPerpDelta.abs().toUint128();
        else if (oldPerpDelta < 0) oi.short -= oldPerpDelta.abs().toUint128();

        if (newPerpDelta > 0) oi.long += newPerpDelta.abs().toUint128();
        else if (newPerpDelta < 0) oi.short += newPerpDelta.abs().toUint128();

        checkUtilization(oi, s.capacity);
        s.openInterest = oi;
    }

    function creditInsurance(PerpStorage storage s, uint256 originalAmt) internal returns (uint256 remainingAmt) {
        if (originalAmt == 0) return 0;

        uint256 debt = s.solvencyState.badDebt;
        if (debt == 0) return originalAmt;

        uint256 debtPayment = originalAmt > debt ? debt : originalAmt;
        s.solvencyState.badDebt = (debt - debtPayment).toUint128();

        remainingAmt = originalAmt - debtPayment;
    }

    function accountBadDebt(PerpStorage storage s, uint256 badDebt) internal {
        uint256 insurance = s.feeFund.insurance;
        if (badDebt <= insurance) {
            s.feeFund.insurance -= badDebt.toUint80();
            return;
        }

        s.feeFund.insurance = 0;
        s.solvencyState.badDebt += (badDebt - insurance).toUint128();
    }

    function socializeLoss(PerpStorage storage s, uint256 originalAmt) internal returns (uint256 remainingAmt) {
        if (originalAmt == 0) return 0;

        IPerp.SolvencyState memory solvency = s.solvencyState;
        uint256 debt = solvency.badDebt;
        uint256 margin = solvency.totalMargin;

        if (debt == 0) return originalAmt;
        if (margin == 0) revert IPerp.NoSystemFunds();

        uint256 fee = debt >= margin ? originalAmt : originalAmt.fullMulDivUp(debt, margin);
        if (fee > debt) fee = debt;

        s.solvencyState.badDebt -= fee.toUint128();
        return originalAmt - fee;
    }

    function settleMaker(
        PerpStorage storage s,
        Env memory env,
        uint256 posId,
        IPerp.Position memory pos,
        int24 tickLower,
        int24 tickUpper,
        uint256 netMargin
    ) internal {
        if (!isTickInitialized(s, env, tickLower)) delete s.ticks[tickLower];
        if (!isTickInitialized(s, env, tickUpper)) delete s.ticks[tickUpper];

        if (pos.delta.amount0() != 0) {
            s.positions[posId] = pos;
            s.takerDetails[posId] =
                IPerp.TakerDetails(s.cumulatives.longUtilPaymentsX96, s.cumulatives.shortUtilPaymentsX96);
            updateOpenInterest(s, 0, pos.delta.amount0());
            emit IPerp.MakerConvertedToTaker();
        } else {
            transferMargin(s, netMargin.toInt128(), IPerpSelf(address(this)).ownerOf(posId));
            IPerpSelf(address(this)).perpBurnPosition(posId);
            delete s.positions[posId];
            emit IPerp.MakerClosed();
        }
        delete s.makerDetails[posId];
    }

    function closeTaker(PerpStorage storage s, uint256 posId, uint256 equity) internal {
        transferMargin(s, equity.toInt128(), IPerpSelf(address(this)).ownerOf(posId));
        IPerpSelf(address(this)).perpBurnPosition(posId);
        delete s.positions[posId];
        delete s.takerDetails[posId];
    }

    function valPnl(Delta delta, uint160 sqrtAmmP, uint160 sqrtPriceL, uint160 sqrtPriceU, uint128 liq, uint256 markP)
        internal
        pure
        returns (uint256 posVal, int256 unrealizedPnl)
    {
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmmP, sqrtPriceL, sqrtPriceU, liq);

        uint256 liquidityVal = perps.fullMulDivN(markP, Q96_RES) + usd;
        posVal = delta.amount0().abs().fullMulDivN(markP, Q96_RES) + delta.amount1().abs();
        unrealizedPnl = liquidityVal.toInt256() - posVal.toInt256();
    }

    function valPnl(Delta delta, uint256 markP) internal pure returns (uint256 posVal, int256 unrealizedPnl) {
        int256 perpVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false);
        posVal = perpVal.abs();
        unrealizedPnl = perpVal + delta.amount1();
    }

    function makerFeesAccrued(
        PerpStorage storage s,
        IPerp.MakerDetails memory maker,
        IPerp.Position memory pos,
        int24 tick
    ) internal view returns (int256) {
        int256 baseFunding = pos.delta.amount0()
            .sFullMulDiv(s.cumulatives.fundingX96 - pos.lastCumlFundingX96, Q96, true);

        uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        IPerp.MakerFunding memory makerFunding = cumlFunding(s, maker.tickLower, maker.tickUpper, tick);

        uint256 perpAmtBelow = LiqAmts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, maker.liquidity);

        int256 deltaCumlFundingBelowX96 = makerFunding.belowX96 - maker.lastCumlFunding.belowX96;
        int256 fundingBelow = perpAmtBelow.toInt256().sFullMulDiv(deltaCumlFundingBelowX96, Q96, true);

        int256 fundingDivSqrtAmmPriceX96 =
            makerFunding.divSqrtPriceWithinX96 - maker.lastCumlFunding.divSqrtPriceWithinX96;

        int256 deltaCumlFundingWithinX96 = makerFunding.withinX96 - maker.lastCumlFunding.withinX96;
        int256 fundingDivSqrtUpperX96 = deltaCumlFundingWithinX96.sFullMulDiv(INT_Q96, sqrtUpperX96, false);
        int256 rangeComponentX96 = fundingDivSqrtAmmPriceX96 - fundingDivSqrtUpperX96;
        int256 fundingWithin = maker.liquidity.toInt256().sFullMulDiv(rangeComponentX96, Q96, true);

        int256 funding = baseFunding + fundingBelow + fundingWithin;
        uint256 utilRewards =
            ((s.cumulatives.longUtilEarningsX96 - maker.lastLongUtilEarningsX96).fullMulDiv(maker.capacity.long, Q96)
                + (s.cumulatives.shortUtilEarningsX96 - maker.lastShortUtilEarningsX96)
                .fullMulDiv(maker.capacity.short, Q96));
        return funding - utilRewards.toInt256();
    }

    function takerFeesAccrued(PerpStorage storage s, IPerp.TakerDetails memory taker, IPerp.Position memory pos)
        internal
        view
        returns (int256)
    {
        int256 perpDelta = pos.delta.amount0();
        int256 funding = perpDelta.sFullMulDiv(s.cumulatives.fundingX96 - pos.lastCumlFundingX96, Q96, true);
        uint256 utilFee;
        if (perpDelta > 0) {
            utilFee =
                perpDelta.abs().fullMulDivUp(s.cumulatives.longUtilPaymentsX96 - taker.lastLongUtilPaymentsX96, Q96);
        } else if (perpDelta < 0) {
            utilFee =
                perpDelta.abs().fullMulDivUp(s.cumulatives.shortUtilPaymentsX96 - taker.lastShortUtilPaymentsX96, Q96);
        }

        return funding + utilFee.toInt256();
    }

    function isTickInitialized(PerpStorage storage, Env memory env, int24 tick) internal view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,,,) = StateLibrary.getTickInfo(POOL_MANAGER, env.poolId, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    function initTick(PerpStorage storage s, int24 tick, int24 currentTick) internal {
        if (tick <= currentTick) {
            s.ticks[tick].cumlFundingOppX96 = s.cumulatives.fundingX96;
            s.ticks[tick].cumlFundingDivSqrtPOppX96 = s.cumulatives.fundingDivSqrtPX96;
        }
    }

    function crossTicks(PerpStorage storage s, Env memory env, int24 startingTick, int24 endingTick, bool zeroForOne)
        internal
    {
        int24 tick = zeroForOne ? startingTick - 1 : startingTick;
        bool isInitialized;

        while (true) {
            (tick, isInitialized) = nextInitializedTickWithinOneWord(env, tick, zeroForOne);

            if (zeroForOne ? tick < endingTick : tick > endingTick) break;

            if (isInitialized) {
                IPerp.TickInfo storage tickInfo = s.ticks[tick];
                tickInfo.cumlFundingOppX96 = s.cumulatives.fundingX96 - tickInfo.cumlFundingOppX96;
                tickInfo.cumlFundingDivSqrtPOppX96 =
                    s.cumulatives.fundingDivSqrtPX96 - tickInfo.cumlFundingDivSqrtPOppX96;
            }
            if (zeroForOne) tick--;
        }
    }

    function cumlFunding(PerpStorage storage s, int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (IPerp.MakerFunding memory makerFunding)
    {
        IPerp.TickInfo storage tickLower = s.ticks[lowerTick];
        IPerp.TickInfo storage tickUpper = s.ticks[upperTick];

        int256 cumlFundingDivSqrtPBelowLowerX96;
        int256 cumlFundingBelowUpperX96;
        int256 cumlFundingDivSqrtPBelowUpperX96;

        if (currentTick >= lowerTick) {
            makerFunding.belowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = tickLower.cumlFundingDivSqrtPOppX96;
        } else {
            makerFunding.belowX96 = s.cumulatives.fundingX96 - tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = s.cumulatives.fundingDivSqrtPX96 - tickLower.cumlFundingDivSqrtPOppX96;
        }

        if (currentTick >= upperTick) {
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = tickUpper.cumlFundingDivSqrtPOppX96;
        } else {
            cumlFundingBelowUpperX96 = s.cumulatives.fundingX96 - tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = s.cumulatives.fundingDivSqrtPX96 - tickUpper.cumlFundingDivSqrtPOppX96;
        }

        makerFunding.withinX96 = cumlFundingBelowUpperX96 - makerFunding.belowX96;
        makerFunding.divSqrtPriceWithinX96 = cumlFundingDivSqrtPBelowUpperX96 - cumlFundingDivSqrtPBelowLowerX96;
    }

    function nextInitializedTickWithinOneWord(Env memory env, int24 tick, bool lte)
        internal
        view
        returns (int24 next, bool initialized)
    {
        unchecked {
            int24 compressed = TickBitmap.compress(tick, TICK_SPACING);

            if (lte) {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
                uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
                uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, env.poolId, wordPos) & mask;

                initialized = masked != 0;
                next = initialized
                    ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * TICK_SPACING
                    : (compressed - int24(uint24(bitPos))) * TICK_SPACING;
            } else {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
                uint256 mask = ~((1 << bitPos) - 1);
                uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, env.poolId, wordPos) & mask;

                initialized = masked != 0;
                next = initialized
                    ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * TICK_SPACING
                    : (compressed + int24(uint24(type(uint8).max - bitPos))) * TICK_SPACING;
            }
        }
    }

    function state(Env memory env) internal view returns (int24 tick, uint160 sqrtAmmPriceX96, uint128 ammPriceX96) {
        (sqrtAmmPriceX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, env.poolId);
        ammPriceX96 = sqrtAmmPriceX96.fullMulDivN(sqrtAmmPriceX96, Q96_RES).toUint128();
    }

    function markPrice(PerpStorage storage s, IPerp.PricePair memory spots, IPerp.PricePair memory emas)
        internal
        view
        returns (uint256)
    {
        return s.modules.pricing.fairPrice(spots.ammPrice, spots.index, emas.ammPrice, emas.index);
    }

    function updateCapacity(PerpStorage storage s, IPerp.Capacity memory cap, bool add) internal {
        IPerp.Capacity memory nextCapacity = s.capacity;
        if (add) {
            nextCapacity.long += cap.long;
            nextCapacity.short += cap.short;
        } else {
            nextCapacity.long -= cap.long;
            nextCapacity.short -= cap.short;
        }
        s.capacity = nextCapacity;
        checkUtilization(s.openInterest, nextCapacity);
    }

    function transferMargin(PerpStorage storage s, int128 marginDelta, address to) internal {
        s.solvencyState.totalMargin = (s.solvencyState.totalMargin.toInt256() + marginDelta).toUint256().toUint128();
        if (marginDelta > 0) SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), marginDelta.abs());
        else if (marginDelta < 0) SafeTransferLib.safeTransfer(USDC, to, socializeLoss(s, marginDelta.abs()));
    }
}
