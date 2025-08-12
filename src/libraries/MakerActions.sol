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
    using LiquidityAmounts for uint160;

    function openMakerPosition(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        IPerpManager.OpenMakerPositionParams calldata params
    ) external returns (uint128 makerPosId) {
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);
        if (params.liquidity == 0) revert IPerpManager.InvalidLiquidity(params.liquidity);

        PoolId perpId = perp.key.toId();

        // scale margin to 18 decimals, and add to total margin
        uint256 scaledMargin = params.margin.scale6To18();
        perp.totalMargin += scaledMargin.toUint128();

        // calculate notional value of liquidity at current price
        (uint160 sqrtPriceX96,,,) = c.poolManager.getSlot0(perpId);
        uint256 notional = liquidityNotional(params.liquidity, sqrtPriceX96, params.tickLower, params.tickUpper);

        // check that opening leverage is within bounds
        uint256 levX96 = notional.mulDiv(FixedPoint96.UINT_Q96, scaledMargin);
        if (levX96 > perp.maxOpeningLevX96) revert IPerpManager.InvalidLevX96(levX96, perp.maxOpeningLevX96);

        // mint underlying lp position
        uint128 perpsBorrowed;
        uint128 usdBorrowed;
        (makerPosId, perpsBorrowed, usdBorrowed) = c.posm.mintLiqPos(
            perp.key,
            params.tickLower,
            params.tickUpper,
            params.liquidity,
            params.maxAmt0In,
            params.maxAmt1In,
            params.timeout
        );

        // update maker position state
        perp.makerPositions[makerPosId] = IPerpManager.MakerPos({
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
        c.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        emit IPerpManager.MakerPositionOpened(perpId, makerPosId, perp.makerPositions[makerPosId], sqrtPriceX96);
    }

    function addMakerMargin(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        IPerpManager.AddMarginParams calldata params
    ) external {
        // validate caller is holder and that margin is nonzero
        address holder = perp.makerPositions[params.posId].holder;
        if (msg.sender != holder) revert IPerpManager.InvalidCaller(msg.sender, holder);
        if (params.margin == 0) revert IPerpManager.InvalidMargin(params.margin);

        // update maker position state and total margin
        perp.makerPositions[params.posId].margin += params.margin;
        perp.totalMargin += params.margin.scale6To18().toUint128();

        // transfer margin from sender to vault
        c.usdc.safeTransferFrom(msg.sender, perp.vault, params.margin);

        emit IPerpManager.MakerMarginAdded(perp.key.toId(), params.posId, params.margin);
    }

    function closeMakerPosition(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        IPerpManager.ClosePositionParams calldata params,
        bool revertChanges
    ) external {
        PoolId perpId = perp.key.toId();
        IPerpManager.MakerPos memory makerPos = perp.makerPositions[params.posId];

        if (!revertChanges) checkLockup(makerPos.entryTimestamp, perp.makerLockupPeriod);

        uint256 scaledMargin = makerPos.margin.scale6To18();
        perp.totalMargin -= scaledMargin.toUint128();

        (uint128 perpsReceived, uint128 usdReceived) = c.posm.burnLiqPos(perp.key, params.posId, params.timeout);

        int128 pnl = int128(usdReceived) - int128(makerPos.usdBorrowed);
        int128 excessPerps = int128(perpsReceived) - int128(makerPos.perpsBorrowed);
        uint128 absExcessPerps = uint128(excessPerps < 0 ? -excessPerps : excessPerps);

        if (excessPerps < 0) {
            // must buy perps to pay back debt
            pnl -= int128(c.router.swapExactOut(perp.key, false, absExcessPerps, params.maxAmt1In, 0, params.timeout));
        } else if (excessPerps > 0) {
            // must sell excess perp contracts
            pnl += int128(c.router.swapExactIn(perp.key, true, absExcessPerps, params.minAmt1Out, 0, params.timeout));
        }

        (uint160 sqrtPriceX96, int24 currentTick) = c.poolManager.getSqrtPriceX96AndTick(perpId);

        int256 funding = makerFunding(perp, makerPos, currentTick);

        uint256 notional = liquidityNotional(makerPos.liquidity, sqrtPriceX96, makerPos.tickLower, makerPos.tickUpper);

        (bool liquidatable, uint256 effectiveMargin, uint256 liquidationFeeAmt) =
            isLiquidatable(perp, scaledMargin, pnl, funding, notional);

        // If margin after fee is below liquidation threshold, handle liquidation payout
        if (liquidatable) {
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            c.usdc.safeTransferFrom(perp.vault, makerPos.holder, effectiveMargin.scale18To6());
            c.usdc.safeTransferFrom(perp.vault, msg.sender, liquidationFeeAmt.scale18To6());
        } else if (makerPos.holder == msg.sender) {
            // If not liquidated and caller is the owner, return full margin
            c.usdc.safeTransferFrom(perp.vault, msg.sender, effectiveMargin.scale18To6());
        } else if (revertChanges) {
            LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, liquidatable);
        } else {
            // Otherwise, caller is not position holder and position is not liquidatable
            revert IPerpManager.InvalidClose(msg.sender, makerPos.holder, false);
        }

        emit IPerpManager.MakerPositionClosed(perpId, params.posId, liquidatable, makerPos, sqrtPriceX96);
        delete perp.makerPositions[params.posId];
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

    function liquidityNotional(uint128 liquidity, uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper)
        internal
        pure
        returns (uint256 notional)
    {
        // get sqrt price at lower and upper ticks
        uint160 sqrtPriceAX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceBX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        // convert liquidity to token amounts at current price
        (uint256 perps, uint256 usd) = sqrtPriceX96.getAmountsForLiquidity(sqrtPriceAX96, sqrtPriceBX96, liquidity);

        // convert currency0Amount (perp contracts) to its value in currency1 (usd)
        uint256 perpsNotional = perps.mulDiv(sqrtPriceX96ToPriceX96(sqrtPriceX96), FixedPoint96.UINT_Q96);

        // currency1Amount is already in USD, so its notional value is its amount
        notional = perpsNotional + usd;
    }

    function sqrtPriceX96ToPriceX96(uint256 sqrtPriceX96) internal pure returns (uint256) {
        return sqrtPriceX96.mulDiv(sqrtPriceX96, FixedPoint96.UINT_Q96);
    }

    function makerFunding(IPerpManager.Perp storage perp, IPerpManager.MakerPos memory makerPos, int24 currentTick)
        internal
        view
        returns (int256)
    {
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

    function checkLockup(uint32 entryTimestamp, uint32 lockupPeriod) internal view {
        // ensure lockupPeriod has passed since entryTimestamp
        if (block.timestamp <= entryTimestamp + lockupPeriod) {
            revert IPerpManager.MakerPositionLocked(block.timestamp, entryTimestamp + lockupPeriod);
        }
    }
}
