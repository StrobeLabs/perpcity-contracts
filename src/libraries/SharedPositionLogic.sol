// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {IPerpManager} from "../interfaces/IPerpManager.sol";
import {MAX_CARDINALITY} from "../utils/Constants.sol";
import {FixedPoint96} from "./FixedPoint96.sol";
import {LivePositionDetailsReverter} from "./LivePositionDetailsReverter.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {TickTWAP} from "./TickTWAP.sol";
import {TokenMath} from "./TokenMath.sol";
import {UniswapV4Utility} from "./UniswapV4Utility.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

library SharedPositionLogic {
    using SafeCastLib for uint256;
    using FixedPointMathLib for uint256;
    using TokenMath for uint256;
    using SafeTransferLib for address;
    using PerpLogic for IPerpManager.Perp;
    using UniswapV4Utility for *;
    using TickTWAP for TickTWAP.Observation[MAX_CARDINALITY];

    function addMargin(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        address holder,
        uint128 scaledMarginToAdd
    )
        external
    {
        (uint160 sqrtPriceX96, int24 currentTick) = c.poolManager.getSqrtPriceX96AndTick(perp.key.toId());

        // update funding accounting
        perp.updateTwPremiums(sqrtPriceX96);
        perp.updatePremiumPerSecond(sqrtPriceX96);

        // update mark twap
        (perp.twapState.index, perp.twapState.cardinality) = perp.twapState.observations.write(
            perp.twapState.index,
            block.timestamp.toUint32(),
            currentTick,
            perp.twapState.cardinality,
            perp.twapState.cardinalityNext
        );

        // validate caller is holder and that margin is nonzero
        if (msg.sender != holder) revert IPerpManager.InvalidCaller(msg.sender, holder);
        if (scaledMarginToAdd == 0) revert IPerpManager.InvalidMargin(scaledMarginToAdd);

        perp.totalMargin += scaledMarginToAdd;

        // transfer margin from sender to vault
        c.usdc.safeTransferFrom(msg.sender, perp.vault, scaledMarginToAdd);
    }

    function closePosition(
        IPerpManager.Perp storage perp,
        address usdc,
        address holder,
        uint256 scaledMargin,
        int128 pnl,
        int256 funding,
        uint256 notional,
        bool revertChanges,
        bool doNotPayout
    )
        internal
        returns (bool wasLiquidation)
    {
        uint256 effectiveMargin;
        uint256 liquidationFeeAmt;

        (wasLiquidation, effectiveMargin, liquidationFeeAmt) =
            isLiquidatable(perp, scaledMargin, pnl, funding, notional);

        if (revertChanges) {
            LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, wasLiquidation);
        } else if (wasLiquidation) {
            // If margin after fee is below liquidation threshold, handle liquidation payout
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            if (!doNotPayout) usdc.safeTransferFrom(perp.vault, holder, effectiveMargin.scale18To6());
            usdc.safeTransferFrom(perp.vault, msg.sender, liquidationFeeAmt.scale18To6());
        } else if (holder == msg.sender) {
            // If not liquidated and caller is the owner, return effective margin
            if (!doNotPayout) usdc.safeTransferFrom(perp.vault, holder, effectiveMargin.scale18To6());
        } else if (doNotPayout) {
            // if not liquidation and caller not holder but force closing, return
            return wasLiquidation;
        } else {
            // Otherwise, caller is not position holder and position is not liquidatable
            revert IPerpManager.InvalidClose(msg.sender, holder, false);
        }
    }

    // expects values scaled to 18 decimals
    function isLiquidatable(
        IPerpManager.Perp storage perp,
        uint256 scaledEntryMargin,
        int128 pnl,
        int256 funding,
        uint256 notional
    )
        internal
        returns (bool liquidatable, uint256 effectiveMargin, uint256 liquidationFeeAmt)
    {
        int256 netMargin = scaledEntryMargin.toInt256() + pnl - funding;

        liquidationFeeAmt = notional.mulDiv(perp.liquidationFeeX96, FixedPoint96.UINT_Q96);

        if (netMargin <= 0) {
            liquidatable = true;
            effectiveMargin = 0;
            liquidationFeeAmt = 0;
            perp.badDebt += uint128(uint256(-netMargin).scale18To6());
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
