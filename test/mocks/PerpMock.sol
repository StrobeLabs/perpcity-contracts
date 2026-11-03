// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PerpAmmLogic } from "src/libraries/PerpAmmLogic.sol";
import { PerpLiquidationLogic } from "src/libraries/PerpLiquidationLogic.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import { PerpUtilizationLogic } from "src/libraries/PerpUtilizationLogic.sol";
import {
    BitmapCache,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    OpenInterest,
    PhysicalCapacity,
    Position,
    PricePair,
    SolvencyState,
    SwapResult,
    Taker,
    TickInfo
} from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";
import { IPerpMockExtension } from "./IPerpMock.sol";

/// @dev Adds internal-state getters, setters and library wrappers to `Perp`. The setters let tests create states
/// that market entry points cannot reach directly. `Base` uses this implementation for each market, and library
/// suites set up market storage through the setters. `IPerpMockExtension` documents each function.
contract PerpMock is Perp, IPerpMockExtension {
    /*//////////////////////////////////////////////////////////////////////////
                                      GETTERS
    //////////////////////////////////////////////////////////////////////////*/

    function emas() external view returns (PricePair memory) {
        return _s.emas;
    }

    function makerCheckpoints(
        int24 lower,
        int24 upper,
        int24 currentTick
    )
        external
        view
        returns (MakerFunding memory funding, uint256 lpFeeGrowthInsideX128)
    {
        funding = PerpLogic.makerCumlFunding(_s, lower, upper, currentTick, TickMath.getSqrtPriceAtTick(upper));
        lpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(_s, lower, upper, currentTick);
    }

    function rawPhysicalCapacity() external view returns (PhysicalCapacity memory) {
        return _s.physicalCap;
    }

    function tickInfo(int24 tick) external view returns (TickInfo memory) {
        return _s.ticks[tick];
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      SETTERS
    //////////////////////////////////////////////////////////////////////////*/

    function setCumulatives(Cumulatives calldata cumls) external {
        _s.cumls = cumls;
    }

    function setFeeFund(FeeFund calldata feeFund_) external {
        _s.feeFund = feeFund_;
    }

    function setFundingState(FundingState calldata fundingState_) external {
        _s.fundingState = fundingState_;
    }

    function setMaker(uint256 posId, Maker calldata maker) external {
        _s.makers[posId] = maker;
    }

    function setOpenInterest(OpenInterest calldata oi) external {
        _s.oi = oi;
    }

    /// @inheritdoc IPerpMockExtension
    function setPositionDelta(uint256 posId, BalanceDelta delta) external {
        _s.positions[posId].delta = delta;
    }

    function setPositionMargin(uint256 posId, uint128 margin) external {
        _s.solvencyState.totalMargin = _s.solvencyState.totalMargin - _s.positions[posId].margin + margin;
        _s.positions[posId].margin = margin;
    }

    function setProtocolFee(uint256 protocolFee_) external {
        _s.protocolFee = protocolFee_;
    }

    function setRawPermissionlessDonationsEnabled(bool enabled) external {
        _s.permissionlessDonationsEnabled = enabled;
    }

    function setRawPhysicalCapacity(PhysicalCapacity calldata physicalCap) external {
        _s.physicalCap = physicalCap;
    }

    function setRawTvlCap(uint256 tvlCap_) external {
        _s.tvlCap = tvlCap_;
    }

    function setSolvencyState(SolvencyState calldata solvencyState_) external {
        _s.solvencyState = solvencyState_;
    }

    function setTaker(uint256 posId, Taker calldata taker) external {
        _s.takers[posId] = taker;
    }

    function setTickInfo(int24 tick, TickInfo calldata info) external {
        _s.ticks[tick] = info;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  LIBRARY MIRRORS
    //////////////////////////////////////////////////////////////////////////*/

    function accountBadDebt(int256 equity) external returns (uint256 remainingEquity) {
        return PerpLiquidationLogic.accountBadDebt(_s, equity);
    }

    function accrueSwapFees(
        uint256 volume,
        uint256 creatorFeeNumerator,
        uint256 insuranceFeeNumerator
    )
        external
        returns (uint256 protocolFeeAmt, uint256 creatorFeeAmt, uint256 insuranceFeeAmt, uint256 feeFundFeeAmt)
    {
        return PerpAmmLogic.accrueSwapFees(_s, volume, creatorFeeNumerator, insuranceFeeNumerator);
    }

    function calcCapacityX64(
        uint160 sqrtAmmPrice,
        uint160 sqrtPriceLower,
        uint160 sqrtPriceUpper,
        uint128 liquidity
    )
        external
        pure
        returns (uint256 longX64, uint256 shortX64)
    {
        return PerpLogic.calcCapacityX64(sqrtAmmPrice, sqrtPriceLower, sqrtPriceUpper, liquidity);
    }

    function capLiqFee(uint256 nominalReward, int256 equityBeforeReward) external pure returns (uint256 paid) {
        return PerpLogic.capLiqFee(nominalReward, equityBeforeReward);
    }

    function checkActionHealth(
        uint24 initMr,
        bool repairEligible,
        int256 preEquity,
        uint256 preVal,
        int256 postMargin,
        int256 postPnl,
        uint256 postVal
    )
        external
        pure
    {
        PerpLogic.checkActionHealth(initMr, repairEligible, preEquity, preVal, postMargin, postPnl, postVal);
    }

    function currentTaker(int128 perpDelta) external view returns (Taker memory) {
        return PerpLogic.currentTaker(_s, perpDelta);
    }

    function healthImproved(
        int256 equityBefore,
        uint256 valBefore,
        int256 equityAfter,
        uint256 valAfter
    )
        external
        pure
        returns (bool)
    {
        return PerpLiquidationLogic.healthImproved(equityBefore, valBefore, equityAfter, valAfter);
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) external pure returns (bool) {
        return PerpLogic.isHealthy(equity, posVal, refMr);
    }

    function lockedInLoss(
        BalanceDelta oldDelta,
        BalanceDelta netDelta,
        int256 margin
    )
        external
        pure
        returns (int256 loss)
    {
        return PerpLogic.lockedInLoss(oldDelta, netDelta, margin);
    }

    function makerCumlFunding(
        Cumulatives calldata cumls,
        int24 lowerTick,
        int24 upperTick,
        int24 currentTick,
        uint160 sqrtPriceU
    )
        external
        view
        returns (MakerFunding memory makerFunding)
    {
        return PerpLogic.makerCumlFunding(_s, cumls, lowerTick, upperTick, currentTick, sqrtPriceU);
    }

    function makerFundingAccrued(
        Cumulatives calldata cumls,
        Position calldata pos,
        Maker calldata maker,
        MakerFunding calldata makerFunding,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU
    )
        external
        pure
        returns (int256 funding)
    {
        return PerpLogic.makerFundingAccrued(cumls, pos, maker, makerFunding, sqrtPriceL, sqrtPriceU);
    }

    function makerMarkLiqFeeBase(
        BalanceDelta delta,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU,
        uint128 liquidity,
        uint128 liquidityAmount,
        uint256 markP
    )
        external
        pure
        returns (uint256 feeBase)
    {
        return PerpLogic.makerMarkLiqFeeBase(delta, sqrtPriceL, sqrtPriceU, liquidity, liquidityAmount, markP);
    }

    function nextInitializedTickWithinOneWord(
        PoolId poolId_,
        int24 tick,
        bool lte,
        BitmapCache calldata bitmap
    )
        external
        view
        returns (int24 next, bool initialized)
    {
        return PerpAmmLogic.nextInitializedTickWithinOneWord(poolId_, tick, lte, bitmap);
    }

    function realizeReserve(uint256 posId, int128 perpDelta) external returns (uint256 insuranceCredit) {
        return PerpLogic.realizeReserve(_s, posId, _s.takers[posId], perpDelta);
    }

    function removeReserveFromMargin(uint256 insuranceCredit) external {
        PerpLogic.removeReserveFromMargin(_s, insuranceCredit);
    }

    function removeSwapFeesFromMargin(SwapResult calldata sr) external {
        PerpLogic.removeSwapFeesFromMargin(_s, sr);
    }

    function reserveAccrued(
        Cumulatives calldata cumls,
        Taker calldata taker,
        int128 perpDelta
    )
        external
        pure
        returns (uint256)
    {
        return PerpUtilizationLogic.reserveAccrued(cumls, taker, perpDelta);
    }

    function rotatePhysicalCapacity(int256 perpDelta, int256 filledPerpDelta) external {
        PerpAmmLogic.rotatePhysicalCapacity(_s, perpDelta, filledPerpDelta);
    }

    function socializeLoss(uint256 originalAmt) external returns (uint256 remainingAmt) {
        return PerpAmmLogic.socializeLoss(_s.solvencyState, originalAmt);
    }

    function split(
        uint256 feePerPerpX96,
        uint128 oi,
        uint128 capacity_
    )
        external
        pure
        returns (uint256 makerReward, uint256 reservePerPerpX96)
    {
        return PerpUtilizationLogic.split(feePerPerpX96, oi, capacity_);
    }

    function takerCloseReserve(
        int128 amount0,
        uint256 valAtMark,
        uint256 sqrtMin,
        uint256 sqrtMax,
        uint256 maxSwapFeeE6
    )
        external
        pure
        returns (uint256)
    {
        return PerpLiquidationLogic.takerCloseReserve(amount0, valAtMark, sqrtMin, sqrtMax, maxSwapFeeE6);
    }

    function takerFeesAccrued(
        Cumulatives calldata cumls,
        Taker calldata taker,
        Position calldata pos
    )
        external
        pure
        returns (int256 total, int256 funding, uint256 util)
    {
        return PerpLogic.takerFeesAccrued(cumls, taker, pos);
    }

    function takerFeesAccrued(
        Taker calldata taker,
        Position calldata pos
    )
        external
        view
        returns (int256 total, int256 funding, uint256 util)
    {
        return PerpLogic.takerFeesAccrued(_s, taker, pos);
    }

    function transferMargin(int128 marginDelta, address to) external {
        PerpLogic.transferMargin(_s, marginDelta, to);
    }

    function updatePhysicalCapacity(uint256 longX64, uint256 shortX64, bool add) external {
        PerpLogic.updatePhysicalCapacity(_s, longX64, shortX64, add);
    }

    function valPnl(
        BalanceDelta delta,
        uint160 sqrtAmmP,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU,
        uint128 liq,
        uint256 markP
    )
        external
        pure
        returns (uint256 posVal, int256 unrealizedPnl)
    {
        return PerpLogic.valPnl(delta, sqrtAmmP, sqrtPriceL, sqrtPriceU, liq, markP);
    }

    function valPnl(BalanceDelta delta, uint256 markP) external pure returns (uint256 posVal, int256 unrealizedPnl) {
        return PerpLogic.valPnl(delta, markP);
    }
}
