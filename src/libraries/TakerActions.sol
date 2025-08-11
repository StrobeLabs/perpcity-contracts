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
import { MoreSignedMath } from "./MoreSignedMath.sol";

library TakerActions {
    using TokenMath for uint128;
    using TokenMath for uint256;
    using SafeCast for *;
    using Math for uint256;
    using UniswapV4Utility for IUniversalRouter;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;
    
    function openTakerPosition(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        IPerpManager.OpenTakerPositionParams memory params
    )
        external
        returns (uint256 takerPosId)
    {
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);
        if (params.leverageX96 > perp.maxOpeningLeverageX96) revert IPerpManager.InvalidLeverage(params.leverageX96, perp.maxOpeningLeverageX96);

        PoolId perpId = perp.poolKey.toId();

        // scale margin to 18 decimals, and add to total margin
        uint256 scaledMargin = params.margin.scale6To18();
        perp.totalMargin += scaledMargin.toUint128();


        uint128 perpsMoved;
        uint128 usdMoved = scaledMargin.mulDiv(params.leverageX96, FixedPoint96.UINT_Q96).toUint128();

        if (params.isLong) {
            // if long, swap usd in for perps out; buying perps
            perpsMoved = contracts.router.swapExactInSingle(
                perp.poolKey, false, usdMoved, params.minAmount0Out, perp.tradingFee, params.expiryWindow
            );
        } else {
            // if short, swap perps in for usd out; borrowing then selling perps
            perpsMoved = contracts.router.swapExactOutSingle(
                perp.poolKey, true, usdMoved, params.maxAmount0In, perp.tradingFee, params.expiryWindow
            );
        }

        takerPosId = perp.nextTakerPosId;
        perp.takerPositions[takerPosId] = IPerpManager.TakerState({
            holder: msg.sender,
            isLong: params.isLong,
            size: perpsMoved,
            margin: params.margin,
            entryValue: usdMoved,
            entryTwPremiumX96: perp.twPremiumX96
        });
        perp.nextTakerPosId++;

        // Transfer margin from the user to the contract
        contracts.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        (uint160 sqrtPriceX96,,,) = contracts.poolManager.getSlot0(perpId);
        emit IPerpManager.TakerPositionOpened(
            perpId, takerPosId, perp.takerPositions[takerPosId], sqrtPriceX96);
    }

    function addTakerMargin(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        PoolId perpId,
        IPerpManager.AddMarginParams memory params
    )
        external
    {
        // validate caller is holder and that margin is nonzero
        address holder = perp.takerPositions[params.posId].holder;
        if (msg.sender != holder) revert IPerpManager.InvalidCaller(msg.sender, holder);
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);

        // update taker position state and total margin
        perp.takerPositions[params.posId].margin += params.margin;
        perp.totalMargin += params.margin.scale6To18().toUint128();

        // transfer margin from sender to vault
        contracts.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        emit IPerpManager.TakerMarginAdded(perpId, params.posId, params.margin);
    }

    function closeTakerPosition(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        IPerpManager.ClosePositionParams memory params,
        bool revertChanges
    )
        external
    {
        IPerpManager.TakerState memory takerPos = perp.takerPositions[params.posId];

        PoolId perpId = perp.poolKey.toId();

        perp.totalMargin -= takerPos.margin.scale6To18().toUint128();

        uint256 notionalValue;
        int256 pnl;

        // Perform the reverse swap in Uniswap V4 pool to close the position
        // For a long: sell Perp AT for USD AT (swap in Perp, get out USD)
        if (takerPos.isLong) {
            uint128 amountIn = takerPos.size;
            // Simulate swap: Perp in, USD out
            // Execute swap: Perp in, USD out
            notionalValue = contracts.router.swapExactInSingle(
                perp.poolKey, true, amountIn, params.minAmount1Out, 0, params.expiryWindow
            );
            // PnL: USD received minus entry value
            pnl = (notionalValue.toInt256() - takerPos.entryValue.toInt256());
        } else {
            // For a short: buy back Perp AT with USD AT (swap in USD, get out Perp)
            uint128 amountOut = takerPos.size;
            // Simulate swap: USD in, Perp out
            // Execute swap: USD in, Perp out
            notionalValue = contracts.router.swapExactOutSingle(
                perp.poolKey, false, amountOut, params.maxAmount1In, 0, params.expiryWindow
            );
            // PnL: entry value minus USD paid to close
            pnl = (takerPos.entryValue.toInt256() - notionalValue.toInt256());
        }

        int256 funding = MoreSignedMath.mulDiv(
            perp.twPremiumX96 - takerPos.entryTwPremiumX96, takerPos.size.toInt256(), FixedPoint96.UINT_Q96
        );
        // Shorts pay/receive the opposite funding sign
        if (!takerPos.isLong) funding = -funding;

        // Calculate effective margin after PnL and funding
        int256 effectiveMargin = takerPos.margin.scale6To18().toInt256() + pnl - funding;

        uint256 liquidationFee = notionalValue.mulDiv(perp.liquidationFeeX96, FixedPoint96.UINT_Q96);

        // If margin is negative, position is liquidated
        if (effectiveMargin < 0) {
            if (revertChanges) {
                LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, true);
            } else {
                perp.badDebt += uint256(-effectiveMargin).toUint128();
                (uint160 sqrtPriceX96,,,) = contracts.poolManager.getSlot0(perpId);
                emit IPerpManager.TakerPositionClosed(perpId, params.posId, true, takerPos, sqrtPriceX96);
                delete perp.takerPositions[params.posId];
                return;
            }
        } else if (uint256(effectiveMargin) < liquidationFee) {
            liquidationFee = uint256(effectiveMargin);
        }

        bool isLiquidatable;

        if (uint256(effectiveMargin) <= liquidationFee) {
            isLiquidatable = true;
        } else {
            uint256 leverageX96 = notionalValue.mulDiv(FixedPoint96.UINT_Q96, (uint256(effectiveMargin) - liquidationFee));
            isLiquidatable = leverageX96 >= perp.liquidationLeverageX96;
        }

        // If margin after fee is below liquidation threshold, handle liquidation payout
        if (isLiquidatable) {
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            contracts.usdc.safeTransferFrom(
                perp.vault, takerPos.holder, (uint256(effectiveMargin) - liquidationFee).scale18To6()
            );
            contracts.usdc.safeTransferFrom(
                perp.vault,
                msg.sender,
                liquidationFee.scale18To6().mulDiv(perp.liquidatorFeeSplitX96, FixedPoint96.UINT_Q96)
            );
        } else if (takerPos.holder == msg.sender) {
            // If not liquidated and caller is the owner, return full margin
            contracts.usdc.safeTransferFrom(perp.vault, takerPos.holder, uint256(effectiveMargin).scale18To6());
        } else {
            // Otherwise, revert
            revert IPerpManager.InvalidClose(msg.sender, takerPos.holder, false);
        }

        if (revertChanges) {
            LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, isLiquidatable);
        } else {
            (uint160 sqrtPriceX96,,,) = contracts.poolManager.getSlot0(perpId);
            emit IPerpManager.TakerPositionClosed(perpId, params.posId, isLiquidatable, takerPos, sqrtPriceX96);
            delete perp.takerPositions[params.posId];
        }
    }
}