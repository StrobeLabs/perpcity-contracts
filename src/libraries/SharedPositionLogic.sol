// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {IPerpManager} from "../interfaces/IPerpManager.sol";
import {FixedPoint96} from "./FixedPoint96.sol";
import {LivePositionDetailsReverter} from "./LivePositionDetailsReverter.sol";
import {TokenMath} from "./TokenMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

library SharedPositionLogic {
    using SafeCastLib for uint256;
    using FixedPointMathLib for uint256;
    using TokenMath for uint256;
    using SafeTransferLib for address;
    using PerpLogic for IPerpManager.Perp;
    using StateLibrary for IPoolManager;

    function addMargin (
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts calldata c,
        address holder,
        uint128 scaledMarginToAdd
    )
        external
    {
        // update funding accounting
        (uint160 sqrtPriceX96,,,) = c.poolManager.getSlot0(perp.key.toId());
        perp.updateTwPremiums(sqrtPriceX96);
        perp.updatePremiumPerSecond(sqrtPriceX96);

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
        bool revertChanges
    )
        internal
        returns (bool wasLiquidation)
    {
        uint256 effectiveMargin;
        uint256 liquidationFeeAmt;

        (wasLiquidation, effectiveMargin, liquidationFeeAmt) =
            isLiquidatable(perp, scaledMargin, pnl, funding, notional);

        // If margin after fee is below liquidation threshold, handle liquidation payout
        if (wasLiquidation) {
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            usdc.safeTransferFrom(perp.vault, holder, effectiveMargin.scale18To6());
            usdc.safeTransferFrom(perp.vault, msg.sender, liquidationFeeAmt.scale18To6());
        } else if (holder == msg.sender) {
            // If not liquidated and caller is the owner, return full margin
            usdc.safeTransferFrom(perp.vault, holder, effectiveMargin.scale18To6());
        } else if (revertChanges) {
            LivePositionDetailsReverter.revertLivePositionDetails(pnl, funding, effectiveMargin, wasLiquidation);
        } else {
            // Otherwise, caller is not position holder and position is not liquidatable
            revert IPerpManager.InvalidClose(msg.sender, holder, false);
        }
    }

    // expects values scaled to 18 decimals
    function isLiquidatable(
        IPerpManager.Perp storage perp,
        uint256 entryMargin,
        int128 pnl,
        int256 funding,
        uint256 notional
    )
        internal
        view
        returns (bool liquidatable, uint256 effectiveMargin, uint256 liquidationFeeAmt)
    {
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
