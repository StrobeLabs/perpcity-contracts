// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { Perp } from "./Perp.sol";
import { IPerpManager } from "../interfaces/IPerpManager.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { FixedPoint96 } from "./FixedPoint96.sol";
import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { TokenMath } from "./TokenMath.sol";
import { UniswapV4Utility } from "./UniswapV4Utility.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { Funding } from "./Funding.sol";
import { LivePositionDetailsReverter } from "./LivePositionDetailsReverter.sol";
import { IUniversalRouter } from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import { Tick } from "./Tick.sol";

library MakerActions {
    using StateLibrary for IPoolManager;
    using Math for uint256;
    using TokenMath for uint256;
    using TokenMath for uint128;
    using UniswapV4Utility for IPositionManager;
    using UniswapV4Utility for IUniversalRouter;
    using UniswapV4Utility for IPoolManager;
    using SafeCast for *;
    using SafeERC20 for IERC20;
    using Tick for mapping(int24 => Tick.GrowthInfo);
    using Funding for mapping(int24 => Tick.GrowthInfo);

    function openMakerPosition(Perp.State storage perp, IPerpManager.Contracts memory contracts, IPerpManager.OpenMakerPositionParams memory params) external returns (uint256 makerPosId) {
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);
        if (params.liquidity == 0) revert IPerpManager.InvalidLiquidity(params.liquidity);

        PoolId perpId = perp.poolKey.toId();

        // scale margin to 18 decimals, and add to total margin
        uint256 scaledMargin = params.margin.scale6To18();
        perp.totalMargin += scaledMargin.toUint128();

        // calculate notional value of liquidity at current price
        (uint160 sqrtPriceX96,,,) = contracts.poolManager.getSlot0(perpId);
        uint256 notional = liquidityNotional(params.liquidity, sqrtPriceX96, params.tickLower, params.tickUpper);

        // check that opening leverage is within bounds
        uint256 leverageX96 = notional.mulDiv(FixedPoint96.UINT_Q96, scaledMargin);
        if (leverageX96 > perp.maxOpeningLeverageX96) revert IPerpManager.InvalidLeverage(leverageX96, perp.maxOpeningLeverageX96);

        // mint underlying lp position
        uint128 perpsBorrowed;
        uint128 usdBorrowed;
        (makerPosId, perpsBorrowed, usdBorrowed) = contracts.positionManager.mintLiquidityPosition(
            perp.poolKey,
            params.tickLower,
            params.tickUpper,
            params.liquidity,
            params.maxAmount0In,
            params.maxAmount1In,
            params.expiryWindow
        );

        // update maker position state
        perp.makerPositions[makerPosId] = IPerpManager.MakerState({
            holder: msg.sender,
            margin: params.margin,
            liquidity: params.liquidity,
            tickLower: params.tickLower,
            tickUpper: params.tickUpper,
            perpsBorrowed: perpsBorrowed,
            usdBorrowed: usdBorrowed,
            entryTwPremiumX96: perp.twPremiumX96,
            entryTwPremiumDivBySqrtPriceX96: perp.twPremiumDivBySqrtPriceX96,
            entryTimestamp: block.timestamp.toUint32()
        });

        // transfer margin from sender to vault
        contracts.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        emit IPerpManager.MakerPositionOpened(perpId, makerPosId, perp.makerPositions[makerPosId], sqrtPriceX96);
    }

    function addMakerMargin(Perp.State storage perp, IPerpManager.Contracts memory contracts, IPerpManager.AddMarginParams memory params) external {
        // validate caller is holder and that margin is nonzero
        address holder = perp.makerPositions[params.posId].holder;
        if (msg.sender != holder) revert IPerpManager.InvalidCaller(msg.sender, holder);
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);

        // update maker position state and total margin
        perp.makerPositions[params.posId].margin += params.margin;
        perp.totalMargin += params.margin.scale6To18().toUint128();
        
        // transfer margin from sender to vault
        contracts.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        emit IPerpManager.MakerMarginAdded(perp.poolKey.toId(), params.posId, params.margin);
    }

    // TODO: CLEAN FROM HERE DOWN
    function closeMakerPosition(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        IPerpManager.ClosePositionParams memory params,
        bool revertChanges
    )
        external
    {
        PoolKey memory poolKey = perp.poolKey;
        PoolId perpId = poolKey.toId();
        IPerpManager.MakerState memory makerPos = perp.makerPositions[params.posId];

        if (!revertChanges && block.timestamp <= makerPos.entryTimestamp + perp.makerLockupPeriod) {
            revert IPerpManager.MakerPositionLocked(block.timestamp, makerPos.entryTimestamp + perp.makerLockupPeriod);
        }

        perp.totalMargin -= makerPos.margin.scale6To18().toUint128();

        (uint128 perpsReceived, uint128 usdReceived) =
            contracts.positionManager.burnLiquidityPosition(poolKey, params.posId, params.expiryWindow);

        int128 pnl = int128(usdReceived) - int128(makerPos.usdBorrowed);
        int128 excessPerps = int128(perpsReceived) - int128(makerPos.perpsBorrowed);
        uint128 excessPerpsAbs = uint128(excessPerps < 0 ? -excessPerps : excessPerps);

        // if maker is last to remove liquidity, there is no liquidity left to swap against, so skip excess resolution
        uint128 liquidity = contracts.poolManager.getLiquidity(perpId);
        if (liquidity > 0) {
            if (excessPerps < 0) {
                // must buy perps to pay back debt
                pnl -= int128(contracts.router.swapExactOutSingle(
                    poolKey, false, excessPerpsAbs, params.maxAmount1In, 0, params.expiryWindow
                ));
            } else if (excessPerps > 0) {
                // must sell excess perp contracts
                pnl += int128(contracts.router.swapExactInSingle(
                    poolKey, true, excessPerpsAbs, params.minAmount1Out, 0, params.expiryWindow
                ));
            }
        }

        (uint160 sqrtPriceX96,int24 currentTick) = contracts.poolManager.getSqrtPriceX96AndTick(perpId);

        int256 funding = makerFunding(perp, makerPos, currentTick);

        int256 effectiveMargin = int256(makerPos.margin.scale6To18()) + pnl - funding;

        uint256 notional = liquidityNotional(makerPos.liquidity, sqrtPriceX96, makerPos.tickLower, makerPos.tickUpper);

        uint256 liquidationFeeAmount = notional.mulDiv(perp.liquidationFeeX96, FixedPoint96.UINT_Q96);

        if (effectiveMargin < 0) {
            if (revertChanges) {
                LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, true);
            } else {
                perp.badDebt += uint256(-effectiveMargin).toUint128();
                emit IPerpManager.MakerPositionClosed(perpId, params.posId, true, makerPos, sqrtPriceX96ToPriceX96(sqrtPriceX96));
                delete perp.makerPositions[params.posId];
                return;
            }
        } else if (uint256(effectiveMargin) < liquidationFeeAmount) {
            liquidationFeeAmount = uint256(effectiveMargin);
        }

        bool isLiquidatable;
        if (uint256(effectiveMargin) <= liquidationFeeAmount) {
            isLiquidatable = true;
        } else {
            uint256 leverageX96 = notional.mulDiv(FixedPoint96.UINT_Q96, uint256(effectiveMargin) - liquidationFeeAmount);
            isLiquidatable = leverageX96 > perp.maxOpeningLeverageX96;
        }
        
        // If margin after fee is below liquidation threshold, handle liquidation payout
        if (isLiquidatable) {
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            contracts.usdc.safeTransferFrom(
                perp.vault, makerPos.holder, (uint256(effectiveMargin) - liquidationFeeAmount).scale18To6()
            );
            contracts.usdc.safeTransferFrom(
                perp.vault,
                msg.sender,
                liquidationFeeAmount.scale18To6().mulDiv(perp.liquidatorFeeSplitX96, FixedPoint96.UINT_Q96)
            );
        } else if (makerPos.holder == msg.sender) {
            // If not liquidated and caller is the owner, return full margin
            contracts.usdc.safeTransferFrom(perp.vault, msg.sender, uint256(effectiveMargin).scale18To6());
        } else {
            // Otherwise, revert
            revert IPerpManager.InvalidClose(msg.sender, makerPos.holder, false);
        }

        if (revertChanges) {
            LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, isLiquidatable);
        } else {
            uint256 markPriceX96 = sqrtPriceX96ToPriceX96(sqrtPriceX96);
            emit IPerpManager.MakerPositionClosed(perpId, params.posId, isLiquidatable, makerPos, markPriceX96);
            delete perp.makerPositions[params.posId];
        }
    }

    function liquidityNotional(
        uint128 liquidity,
        uint160 sqrtPriceX96,
        int24 tickLower,
        int24 tickUpper
    ) internal pure returns (uint256 notional) {
        // get sqrt price at lower and upper ticks
        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        // convert liquidity to token amounts at current price
        (uint256 currency0Amount, uint256 currency1Amount) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtPriceLowerX96, sqrtPriceUpperX96, liquidity);

        // convert currency0Amount (perp contracts) to its value in currency1 (usd)
        uint256 currency0Notional =
            currency0Amount.mulDiv(sqrtPriceX96ToPriceX96(sqrtPriceX96), FixedPoint96.UINT_Q96);

        // currency1Amount is already in USD, so its notional value is its amount
        notional = currency0Notional + currency1Amount;
    }

    function sqrtPriceX96ToPriceX96(uint256 sqrtPriceX96) internal pure returns (uint256) {
        return sqrtPriceX96.mulDiv(sqrtPriceX96, FixedPoint96.UINT_Q96);
    }

    function makerFunding(
        Perp.State storage perp,
        IPerpManager.MakerState memory makerPos,
        int24 currentTick
    ) internal view returns (int256) {
        return Funding.calcPendingFundingPaymentWithLiquidityCoefficient(
            makerPos.perpsBorrowed.toInt256(),
            makerPos.entryTwPremiumX96,
            Funding.Growth({
                twPremiumX96: perp.twPremiumX96,
                twPremiumDivBySqrtPriceX96: perp.twPremiumDivBySqrtPriceX96
            }),
            Funding.calcLiquidityCoefficientInFundingPaymentByOrder(
                makerPos.liquidity,
                makerPos.tickLower,
                makerPos.tickUpper,
                perp.tickGrowthInfo.getAllFundingGrowth(
                    makerPos.tickLower,
                    makerPos.tickUpper,
                    currentTick,
                    perp.twPremiumX96,
                    perp.twPremiumDivBySqrtPriceX96
                )
            )
        );
    }
}