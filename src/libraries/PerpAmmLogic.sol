// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "../interfaces/IPerp.sol";
import {Errors} from "./Errors.sol";
import {
    E6,
    MAX_SWAP_SQRT_PRICE,
    MIN_SWAP_SQRT_PRICE,
    MODIFY_LIQUIDITY,
    POOL_MANAGER,
    Q96_RES,
    SWAP
} from "./Constants.sol";
import {FeeFund, ImpactInputs, PerpStorage, PhysicalCapacity, Snapshot, SolvencyState, SwapResult} from "./Structs.sol";
import {PerpTickLogic} from "./PerpTickLogic.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

library PerpAmmLogic {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /*//////////////////////////////////////////////////////////////////////////
                                LIQUIDITY AND SWAPS
    //////////////////////////////////////////////////////////////////////////*/

    function modifyLiquidity(uint256 posId, int24 tickLower, int24 tickUpper, int128 liquidityDelta)
        internal
        returns (Delta)
    {
        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: liquidityDelta, salt: bytes32(posId)
        });
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(MODIFY_LIQUIDITY, abi.encode(params)));
        (Delta totalDelta, Delta feeDelta) = abi.decode(encodedDelta, (Delta, Delta));

        return totalDelta - feeDelta;
    }

    /// @notice Executes a taker swap against the market's V4 pool and accrues swap fees.
    /// @param snap Fee rates and the tick-walk cursor. A flip open hop may rebuild tick / sqrt / amm spot
    /// from the post-close pool while leaving index, EMAs, and mark frozen.
    /// @param checkPriceImpact When true, requires the post-swap AMM sqrt price inside the PriceImpact band
    /// relaxed about `impactAnchorSqrt`. When false, skips that require (flip close hop).
    /// @param impactAnchorSqrt Pre-trade pool sqrt used only for band relaxation.
    /// @param impactInputs Pre-trade spots / EMAs / mark for `sqrtPriceBounds`. Never the rebuilt snap spots.
    function swap(
        PerpStorage storage s,
        PoolId poolId,
        int256 perpDelta,
        Snapshot memory snap,
        bool checkPriceImpact,
        uint160 impactAnchorSqrt,
        ImpactInputs memory impactInputs
    ) external returns (SwapResult memory sr) {
        if (perpDelta == 0) {
            return SwapResult({
                delta: Delta.wrap(0),
                ammPrice: snap.spots.ammPrice,
                totalFeeAmt: 0,
                lpFeeAmt: 0,
                protocolFeeAmt: 0,
                creatorFeeAmt: 0,
                insuranceFeeAmt: 0,
                feeFundFeeAmt: 0
            });
        }

        bool zfo = perpDelta < 0;
        uint128 startingLiquidity = StateLibrary.getLiquidity(POOL_MANAGER, poolId);
        // Price limits are clamped to the allowed maker tick band so the pool can never rest where
        // every allowed range is inactive (currentTick == MAX_TICK strands buys until a sell
        // re-enters the band). Swaps needing liquidity beyond the band stop at the limit and fail
        // the all-or-nothing fill check below; a swap starting exactly at a limit is rejected by
        // the pool's own price-limit validation instead.
        SwapParams memory params = SwapParams({
            zeroForOne: zfo,
            amountSpecified: perpDelta,
            sqrtPriceLimitX96: zfo ? MIN_SWAP_SQRT_PRICE : MAX_SWAP_SQRT_PRICE
        });
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(SWAP, abi.encode(params)));
        sr.delta = abi.decode(encodedDelta, (Delta));

        require(sr.delta.amount0() == perpDelta, Errors.InsufficientLiquidityToFill());
        rotatePhysicalCapacity(s, perpDelta);

        int24 tick;
        uint160 sqrtAmmPrice;
        (tick, sqrtAmmPrice, sr.ammPrice) = _poolState(poolId);

        if (checkPriceImpact) {
            (uint256 sqrtMin, uint256 sqrtMax) = s.modules.priceImpact
                .sqrtPriceBounds(
                    impactInputs.ammPrice,
                    impactInputs.index,
                    impactInputs.emaAmmPrice,
                    impactInputs.emaIndex,
                    impactInputs.markPrice
                );
            // Relax whichever side excludes the action's pre-trade price. A mark move, a tightened bound, or a
            // market created away from the index can strand the amm outside the band, and only movement toward
            // the mark stays open; inside the band this is a no-op. impactAnchorSqrt is the pool's exact
            // pre-trade value, where the truncated spots.ammPrice would round a wei low and reject swaps
            // that do not move the price.
            if (sqrtMin > impactAnchorSqrt) sqrtMin = impactAnchorSqrt;
            if (sqrtMax < impactAnchorSqrt) sqrtMax = impactAnchorSqrt;
            require(sqrtAmmPrice >= sqrtMin && sqrtAmmPrice <= sqrtMax, Errors.PriceImpactTooHigh());
        }

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) =
            s.modules.fees.fees(startingLiquidity, snap.spots, snap.emas);
        validateSwapFeeRates(s.protocolFee, creatorFee, insuranceFee, lpFee);
        sr.lpFeeAmt =
            PerpTickLogic.crossTicksAndAccrueLpFees(s, poolId, snap, tick, sqrtAmmPrice, zfo, lpFee, startingLiquidity);
        (sr.protocolFeeAmt, sr.creatorFeeAmt, sr.insuranceFeeAmt, sr.feeFundFeeAmt) =
            accrueSwapFees(s, sr.delta.amount1().abs(), s.protocolFee, creatorFee, insuranceFee);

        sr.totalFeeAmt = (sr.lpFeeAmt + sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toInt256();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 PHYSICAL CAPACITY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Rotates the swap's exact filled amount between the two close-capacity directions: a buy consumes
    /// short-close depth and creates the same long-close room below the new price; a sell does the opposite,
    /// so a taker round trip restores both directions. Draining a direction below zero reverts with the
    /// coverage errors — the post-OI check would fail on the same state.
    function rotatePhysicalCapacity(PerpStorage storage s, int256 filledPerpDelta) internal {
        PhysicalCapacity memory phys = s.physicalCap;
        uint256 filledX64 = filledPerpDelta.abs() << 64;
        if (filledPerpDelta > 0) {
            require(filledX64 <= phys.shortCloseX64, Errors.ShortCloseCapacityExceeded());
            phys.shortCloseX64 -= filledX64;
            phys.longCloseX64 += filledX64;
        } else {
            require(filledX64 <= phys.longCloseX64, Errors.LongCloseCapacityExceeded());
            phys.longCloseX64 -= filledX64;
            phys.shortCloseX64 += filledX64;
        }
        s.physicalCap = phys;
        emit IPerp.PhysicalCapacityUpdated(phys);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     SWAP FEES
    //////////////////////////////////////////////////////////////////////////*/

    function accrueSwapFees(
        PerpStorage storage s,
        uint256 volume,
        uint256 protocolFee,
        uint24 creatorFee,
        uint24 insuranceFee
    ) internal returns (uint256 protocolFeeAmt, uint256 creatorFeeAmt, uint256 insuranceFeeAmt, uint256 feeFundFeeAmt) {
        protocolFeeAmt = volume.fullMulDivUp(protocolFee, E6);
        creatorFeeAmt = volume.fullMulDivUp(creatorFee, E6);
        insuranceFeeAmt = volume.fullMulDivUp(insuranceFee, E6);
        FeeFund memory feeFund = s.feeFund;
        uint256 nonInsuranceFeeAmt = protocolFeeAmt + creatorFeeAmt;
        uint256 remainingNonInsuranceFees = _socializeLoss(s.solvencyState, nonInsuranceFeeAmt);
        if (nonInsuranceFeeAmt != 0) {
            uint256 protocolFees = remainingNonInsuranceFees.fullMulDiv(protocolFeeAmt, nonInsuranceFeeAmt);
            feeFund.protocolFees += protocolFees.toUint80();
            feeFund.creatorFees += (remainingNonInsuranceFees - protocolFees).toUint80();
        }
        uint256 remainingInsuranceFees = _creditInsurance(s.solvencyState, insuranceFeeAmt);
        feeFund.insurance += remainingInsuranceFees.toUint80();
        feeFundFeeAmt = remainingNonInsuranceFees + remainingInsuranceFees;
        s.feeFund = feeFund;
    }

    function validateSwapFeeRates(uint256 protocolFee, uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
        internal
        pure
    {
        uint256 moduleFee = uint256(creatorFee) + insuranceFee + lpFee;
        require(moduleFee <= E6 && protocolFee <= E6 - moduleFee, Errors.AggregateSwapFeesTooHigh());
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      SOLVENCY
    //////////////////////////////////////////////////////////////////////////*/

    function creditInsurance(SolvencyState storage solvency, uint256 originalAmt)
        external
        returns (uint256 remainingAmt)
    {
        return _creditInsurance(solvency, originalAmt);
    }

    function socializeLoss(SolvencyState storage solvency, uint256 originalAmt)
        external
        returns (uint256 remainingAmt)
    {
        return _socializeLoss(solvency, originalAmt);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     POOL STATE
    //////////////////////////////////////////////////////////////////////////*/

    function poolState(PoolId poolId) external view returns (int24 tick, uint160 sqrtAmmPriceX96, uint128 ammPriceX96) {
        return _poolState(poolId);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      PRIVATE
    //////////////////////////////////////////////////////////////////////////*/

    function _creditInsurance(SolvencyState storage solvency, uint256 originalAmt)
        private
        returns (uint256 remainingAmt)
    {
        if (originalAmt == 0) return 0;

        uint256 debt = solvency.badDebt;
        if (debt == 0) return originalAmt;

        uint256 debtPayment = originalAmt > debt ? debt : originalAmt;
        solvency.badDebt = (debt - debtPayment).toUint128();

        remainingAmt = originalAmt - debtPayment;
    }

    function _poolState(PoolId poolId) private view returns (int24 tick, uint160 sqrtAmmPriceX96, uint128 ammPriceX96) {
        (sqrtAmmPriceX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        ammPriceX96 = uint128(sqrtAmmPriceX96.fullMulDivN(sqrtAmmPriceX96, Q96_RES));
    }

    function _socializeLoss(SolvencyState storage solvency, uint256 originalAmt)
        private
        returns (uint256 remainingAmt)
    {
        if (originalAmt == 0) return 0;

        uint256 debt = solvency.badDebt;
        uint256 margin = solvency.totalMargin;

        if (debt == 0) return originalAmt;
        require(margin != 0, Errors.NoSystemFunds());

        uint256 claimBase = margin + debt;

        uint256 fee = originalAmt.fullMulDivUp(debt, claimBase);
        if (fee > debt) fee = debt;

        solvency.badDebt -= fee.toUint128();

        emit IPerp.LossSocialized(originalAmt, fee, solvency.badDebt);
        return originalAmt - fee;
    }
}
