// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {PerpLogic} from "./PerpLogic.sol";
import {IPerpManager} from "../interfaces/IPerpManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FixedPoint96} from "./FixedPoint96.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TokenMath} from "./TokenMath.sol";
import {UniswapV4Utility} from "./UniswapV4Utility.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Funding} from "./Funding.sol";
import {LivePositionDetailsReverter} from "./LivePositionDetailsReverter.sol";
import {IUniversalRouter} from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import {Tick} from "./Tick.sol";
import {MoreSignedMath} from "./MoreSignedMath.sol";

library TakerActions {
    using TokenMath for uint128;
    using TokenMath for uint256;
    using SafeCast for *;
    using Math for uint256;
    using UniswapV4Utility for IUniversalRouter;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    function openTakerPosition(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        IPerpManager.OpenTakerPositionParams calldata params
    ) external returns (uint128 takerPosId) {
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);
        uint256 lev = params.levX96;
        uint128 maxLev = perp.maxOpeningLevX96;
        if (lev > maxLev) revert IPerpManager.InvalidLevX96(lev, maxLev);

        PoolId perpId = perp.key.toId();

        // scale margin to 18 decimals, and add to total margin
        uint256 scaledMargin = params.margin.scale6To18();
        perp.totalMargin += scaledMargin.toUint128();

        uint128 size;
        uint128 value = scaledMargin.mulDiv(params.levX96, FixedPoint96.UINT_Q96).toUint128();

        if (params.isLong) {
            // if long, swap usd in for perps out; buying perps
            size = c.router.swapExactIn(perp.key, false, value, params.minAmt0Out, perp.tradingFee, params.timeout);
        } else {
            // if short, swap perps in for usd out; borrowing then selling perps
            size = c.router.swapExactOut(perp.key, true, value, params.maxAmt0In, perp.tradingFee, params.timeout);
        }

        takerPosId = perp.nextTakerPosId;
        perp.nextTakerPosId++;

        perp.takerPositions[takerPosId] = IPerpManager.TakerPos({
            holder: msg.sender,
            isLong: params.isLong,
            size: size,
            margin: params.margin,
            entryValue: value,
            entryTwPremiumX96: perp.twPremiumX96
        });

        // Transfer margin from the user to the contract
        c.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        (uint160 sqrtPriceX96,,,) = c.poolManager.getSlot0(perpId);
        emit IPerpManager.TakerPositionOpened(perpId, takerPosId, perp.takerPositions[takerPosId], sqrtPriceX96);
    }

    function addTakerMargin(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        PoolId perpId,
        IPerpManager.AddMarginParams calldata params
    ) external {
        // validate caller is holder and that margin is nonzero
        address holder = perp.takerPositions[params.posId].holder;
        if (msg.sender != holder) revert IPerpManager.InvalidCaller(msg.sender, holder);
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);

        // update taker position state and total margin
        perp.takerPositions[params.posId].margin += params.margin;
        perp.totalMargin += params.margin.scale6To18().toUint128();

        // transfer margin from sender to vault
        c.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        emit IPerpManager.TakerMarginAdded(perpId, params.posId, params.margin);
    }

    function closeTakerPosition(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        IPerpManager.ClosePositionParams calldata params,
        bool revertChanges
    ) external {
        PoolId perpId = perp.key.toId();

        IPerpManager.TakerPos memory takerPos = perp.takerPositions[params.posId];

        uint256 scaledMargin = takerPos.margin.scale6To18();
        perp.totalMargin -= scaledMargin.toUint128();

        uint128 notional;
        int128 pnl;

        if (takerPos.isLong) {
            // sell perps for usd (swap in perps, get out usd)
            uint128 amountIn = takerPos.size;
            notional = c.router.swapExactIn(perp.key, true, amountIn, params.minAmt1Out, 0, params.timeout);
            // usd received minus entry cost
            pnl = int128(notional) - int128(takerPos.entryValue);
        } else {
            // buy back perps for usd (swap in usd, get out perps)
            uint128 amountOut = takerPos.size;
            notional = c.router.swapExactOut(perp.key, false, amountOut, params.maxAmt1In, 0, params.timeout);
            // entry loan value minus usd used to buy back and pay debt
            pnl = int128(takerPos.entryValue) - int128(notional);
        }

        int256 funding = takerFunding(perp, takerPos);

        (bool liquidatable, uint256 effectiveMargin, uint256 liquidationFeeAmt) =
            isLiquidatable(perp, scaledMargin, pnl, funding, notional);

        // If margin after fee is below liquidation threshold, handle liquidation payout
        if (liquidatable) {
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            c.usdc.safeTransferFrom(perp.vault, takerPos.holder, effectiveMargin.scale18To6());
            c.usdc.safeTransferFrom(perp.vault, msg.sender, liquidationFeeAmt);
        } else if (takerPos.holder == msg.sender) {
            // If not liquidated and caller is the owner, return full margin
            c.usdc.safeTransferFrom(perp.vault, takerPos.holder, effectiveMargin.scale18To6());
        } else if (revertChanges) {
            LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, liquidatable);
        } else {
            // Otherwise, caller is not position holder and position is not liquidatable
            revert IPerpManager.InvalidClose(msg.sender, takerPos.holder, false);
        }

        (uint160 sqrtPriceX96,,,) = c.poolManager.getSlot0(perpId);
        emit IPerpManager.TakerPositionClosed(perpId, params.posId, liquidatable, takerPos, sqrtPriceX96);
        delete perp.takerPositions[params.posId];
    }

    function takerFunding(IPerpManager.Perp storage perp, IPerpManager.TakerPos memory takerPos)
        internal
        view
        returns (int256 funding)
    {
        int256 twPremiumGrowthX96 = perp.twPremiumX96 - takerPos.entryTwPremiumX96;
        funding = MoreSignedMath.mulDiv(twPremiumGrowthX96, takerPos.size.toInt256(), FixedPoint96.UINT_Q96);

        if (!takerPos.isLong) funding = -funding;
    }

    // expects values scaled to 18 decimals
    function isLiquidatable(
        IPerpManager.Perp storage perp,
        uint256 entryMargin,
        int128 pnl,
        int256 funding,
        uint256 notional
    ) internal view returns (bool liquidatable, uint256 effectiveMargin, uint256 liquidationFeeAmt) {
        int256 netMargin = entryMargin.toInt256() + pnl - funding;

        liquidationFeeAmt = notional.mulDiv(perp.liquidationFeeX96, FixedPoint96.UINT_Q96);

        if (netMargin <= 0) {
            liquidatable = true;
            effectiveMargin = 0;
            liquidationFeeAmt = 0;
        } else if (uint256(netMargin) <= liquidationFeeAmt) {
            liquidatable = true;
            effectiveMargin = 0;
            liquidationFeeAmt = uint256(netMargin);
        } else {
            effectiveMargin = uint256(netMargin);
            uint256 netMarginWithFee = effectiveMargin - liquidationFeeAmt;

            uint256 levX96 = notional.mulDiv(FixedPoint96.UINT_Q96, netMarginWithFee);
            liquidatable = levX96 > perp.maxOpeningLevX96;

            if (liquidatable) effectiveMargin = netMarginWithFee;
        }
    }
}
