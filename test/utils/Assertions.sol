// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { BalanceDelta, BalanceDeltaLibrary } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import {
    Position,
    Maker,
    Taker,
    MakerFunding,
    Capacity,
    OpenInterest,
    PhysicalCapacity,
    FeeFund,
    FundingState,
    SolvencyState,
    UtilizationBand,
    Cumulatives,
    PricePair,
    Rates,
    TickInfo,
    Modules,
    PositionPreview,
    Claim,
    ClaimStatus,
    ExitRateLimit
} from "src/libraries/Structs.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";

/// @dev Field-level equality and common post-settlement checks shared by the test suites.
abstract contract Assertions is StdAssertions {
    using BalanceDeltaLibrary for BalanceDelta;

    function assertEq(Position memory actual, Position memory expected) internal pure {
        assertEq(actual, expected, "Position");
    }

    function assertEq(Position memory actual, Position memory expected, string memory context) internal pure {
        assertEq(actual.delta, expected.delta, string.concat(context, ".delta"));
        assertEq(actual.margin, expected.margin, string.concat(context, ".margin"));
        assertEq(actual.lastCumlFundingX96, expected.lastCumlFundingX96, string.concat(context, ".lastCumlFundingX96"));
    }

    function assertEq(Maker memory actual, Maker memory expected) internal pure {
        assertEq(actual, expected, "Maker");
    }

    function assertEq(Maker memory actual, Maker memory expected, string memory context) internal pure {
        assertEq(actual.tickLower, expected.tickLower, string.concat(context, ".tickLower"));
        assertEq(actual.tickUpper, expected.tickUpper, string.concat(context, ".tickUpper"));
        assertEq(actual.liquidity, expected.liquidity, string.concat(context, ".liquidity"));
        assertEq(
            actual.lastLpFeeGrowthInsideX128,
            expected.lastLpFeeGrowthInsideX128,
            string.concat(context, ".lastLpFeeGrowthInsideX128")
        );
        assertEq(actual.lastCumlFunding, expected.lastCumlFunding, string.concat(context, ".lastCumlFunding"));
        assertEq(
            actual.lastFundingCorrectionX128,
            expected.lastFundingCorrectionX128,
            string.concat(context, ".lastFundingCorrectionX128")
        );
    }

    function assertEq(Taker memory actual, Taker memory expected) internal pure {
        assertEq(actual, expected, "Taker");
    }

    function assertEq(Taker memory actual, Taker memory expected, string memory context) internal pure {
        assertEq(
            actual.lastUtilPaymentsX96, expected.lastUtilPaymentsX96, string.concat(context, ".lastUtilPaymentsX96")
        );
        assertEq(
            actual.lastReserveUtilPaymentsX96,
            expected.lastReserveUtilPaymentsX96,
            string.concat(context, ".lastReserveUtilPaymentsX96")
        );
    }

    function assertEq(MakerFunding memory actual, MakerFunding memory expected) internal pure {
        assertEq(actual, expected, "MakerFunding");
    }

    function assertEq(MakerFunding memory actual, MakerFunding memory expected, string memory context) internal pure {
        assertEq(actual.belowX96, expected.belowX96, string.concat(context, ".belowX96"));
        assertEq(
            actual.withinInventoryX192, expected.withinInventoryX192, string.concat(context, ".withinInventoryX192")
        );
    }

    function assertEq(Capacity memory actual, Capacity memory expected) internal pure {
        assertEq(actual, expected, "Capacity");
    }

    function assertEq(Capacity memory actual, Capacity memory expected, string memory context) internal pure {
        assertEq(actual.long, expected.long, string.concat(context, ".long"));
        assertEq(actual.short, expected.short, string.concat(context, ".short"));
    }

    function assertEq(OpenInterest memory actual, OpenInterest memory expected) internal pure {
        assertEq(actual, expected, "OpenInterest");
    }

    function assertEq(OpenInterest memory actual, OpenInterest memory expected, string memory context) internal pure {
        assertEq(actual.long, expected.long, string.concat(context, ".long"));
        assertEq(actual.short, expected.short, string.concat(context, ".short"));
    }

    function assertEq(PhysicalCapacity memory actual, PhysicalCapacity memory expected) internal pure {
        assertEq(actual, expected, "PhysicalCapacity");
    }

    function assertEq(
        PhysicalCapacity memory actual,
        PhysicalCapacity memory expected,
        string memory context
    )
        internal
        pure
    {
        assertEq(actual.longCloseX64, expected.longCloseX64, string.concat(context, ".longCloseX64"));
        assertEq(actual.shortCloseX64, expected.shortCloseX64, string.concat(context, ".shortCloseX64"));
    }

    function assertEq(FeeFund memory actual, FeeFund memory expected) internal pure {
        assertEq(actual, expected, "FeeFund");
    }

    function assertEq(FeeFund memory actual, FeeFund memory expected, string memory context) internal pure {
        assertEq(actual.insurance, expected.insurance, string.concat(context, ".insurance"));
        assertEq(actual.creatorFees, expected.creatorFees, string.concat(context, ".creatorFees"));
        assertEq(actual.protocolFees, expected.protocolFees, string.concat(context, ".protocolFees"));
    }

    function assertEq(FundingState memory actual, FundingState memory expected) internal pure {
        assertEq(actual, expected, "FundingState");
    }

    function assertEq(FundingState memory actual, FundingState memory expected, string memory context) internal pure {
        assertEq(actual.baseX96, expected.baseX96, string.concat(context, ".baseX96"));
        assertEq(actual.inventoryX96, expected.inventoryX96, string.concat(context, ".inventoryX96"));
        assertEq(actual.makerLiquidity, expected.makerLiquidity, string.concat(context, ".makerLiquidity"));
    }

    function assertEq(SolvencyState memory actual, SolvencyState memory expected) internal pure {
        assertEq(actual, expected, "SolvencyState");
    }

    function assertEq(SolvencyState memory actual, SolvencyState memory expected, string memory context) internal pure {
        assertEq(actual.badDebt, expected.badDebt, string.concat(context, ".badDebt"));
        assertEq(actual.totalMargin, expected.totalMargin, string.concat(context, ".totalMargin"));
    }

    function assertEq(UtilizationBand memory actual, UtilizationBand memory expected) internal pure {
        assertEq(actual, expected, "UtilizationBand");
    }

    function assertEq(
        UtilizationBand memory actual,
        UtilizationBand memory expected,
        string memory context
    )
        internal
        pure
    {
        assertEq(actual.lower, expected.lower, string.concat(context, ".lower"));
        assertEq(actual.upper, expected.upper, string.concat(context, ".upper"));
    }

    function assertEq(Cumulatives memory actual, Cumulatives memory expected) internal pure {
        assertEq(actual, expected, "Cumulatives");
    }

    function assertEq(Cumulatives memory actual, Cumulatives memory expected, string memory context) internal pure {
        assertEq(actual.fundingX96, expected.fundingX96, string.concat(context, ".fundingX96"));
        assertEq(
            actual.fundingDivSqrtPX192, expected.fundingDivSqrtPX192, string.concat(context, ".fundingDivSqrtPX192")
        );
        assertEq(
            actual.lpFeeGrowthGlobalX128,
            expected.lpFeeGrowthGlobalX128,
            string.concat(context, ".lpFeeGrowthGlobalX128")
        );
        assertEq(
            actual.longUtilPaymentsX96, expected.longUtilPaymentsX96, string.concat(context, ".longUtilPaymentsX96")
        );
        assertEq(
            actual.shortUtilPaymentsX96, expected.shortUtilPaymentsX96, string.concat(context, ".shortUtilPaymentsX96")
        );
        assertEq(
            actual.longReserveUtilPaymentsX96,
            expected.longReserveUtilPaymentsX96,
            string.concat(context, ".longReserveUtilPaymentsX96")
        );
        assertEq(
            actual.shortReserveUtilPaymentsX96,
            expected.shortReserveUtilPaymentsX96,
            string.concat(context, ".shortReserveUtilPaymentsX96")
        );
        assertEq(
            actual.fundingCorrectionX128,
            expected.fundingCorrectionX128,
            string.concat(context, ".fundingCorrectionX128")
        );
    }

    function assertEq(PricePair memory actual, PricePair memory expected) internal pure {
        assertEq(actual, expected, "PricePair");
    }

    function assertEq(PricePair memory actual, PricePair memory expected, string memory context) internal pure {
        assertEq(actual.ammPrice, expected.ammPrice, string.concat(context, ".ammPrice"));
        assertEq(actual.index, expected.index, string.concat(context, ".index"));
    }

    function assertEq(Rates memory actual, Rates memory expected) internal pure {
        assertEq(actual, expected, "Rates");
    }

    function assertEq(Rates memory actual, Rates memory expected, string memory context) internal pure {
        assertEq(actual.fundingPerDay, expected.fundingPerDay, string.concat(context, ".fundingPerDay"));
        assertEq(actual.longUtilFeePerDay, expected.longUtilFeePerDay, string.concat(context, ".longUtilFeePerDay"));
        assertEq(actual.shortUtilFeePerDay, expected.shortUtilFeePerDay, string.concat(context, ".shortUtilFeePerDay"));
        assertEq(actual.lastTouch, expected.lastTouch, string.concat(context, ".lastTouch"));
        assertEq(actual.lastMark, expected.lastMark, string.concat(context, ".lastMark"));
    }

    function assertEq(TickInfo memory actual, TickInfo memory expected) internal pure {
        assertEq(actual, expected, "TickInfo");
    }

    function assertEq(TickInfo memory actual, TickInfo memory expected, string memory context) internal pure {
        assertEq(actual.cumlFundingOppX96, expected.cumlFundingOppX96, string.concat(context, ".cumlFundingOppX96"));
        assertEq(
            actual.cumlFundingDivSqrtPOppX192,
            expected.cumlFundingDivSqrtPOppX192,
            string.concat(context, ".cumlFundingDivSqrtPOppX192")
        );
        assertEq(
            actual.lpFeeGrowthOutsideX128,
            expected.lpFeeGrowthOutsideX128,
            string.concat(context, ".lpFeeGrowthOutsideX128")
        );
    }

    function assertEq(Modules memory actual, Modules memory expected) internal pure {
        assertEq(actual, expected, "Modules");
    }

    function assertEq(Modules memory actual, Modules memory expected, string memory context) internal pure {
        assertEq(address(actual.beacon), address(expected.beacon), string.concat(context, ".beacon"));
        assertEq(address(actual.fees), address(expected.fees), string.concat(context, ".fees"));
        assertEq(address(actual.funding), address(expected.funding), string.concat(context, ".funding"));
        assertEq(address(actual.marginRatios), address(expected.marginRatios), string.concat(context, ".marginRatios"));
        assertEq(address(actual.priceImpact), address(expected.priceImpact), string.concat(context, ".priceImpact"));
        assertEq(address(actual.pricing), address(expected.pricing), string.concat(context, ".pricing"));
    }

    function assertEq(PositionPreview memory actual, PositionPreview memory expected) internal pure {
        assertEq(actual, expected, "PositionPreview");
    }

    function assertEq(
        PositionPreview memory actual,
        PositionPreview memory expected,
        string memory context
    )
        internal
        pure
    {
        assertEq(actual.isMaker, expected.isMaker, string.concat(context, ".isMaker"));
        assertEq(actual.markPrice, expected.markPrice, string.concat(context, ".markPrice"));
        assertEq(actual.settledMargin, expected.settledMargin, string.concat(context, ".settledMargin"));
        assertEq(actual.pendingLpFees, expected.pendingLpFees, string.concat(context, ".pendingLpFees"));
        assertEq(actual.pendingFunding, expected.pendingFunding, string.concat(context, ".pendingFunding"));
        assertEq(actual.pendingUtil, expected.pendingUtil, string.concat(context, ".pendingUtil"));
        assertEq(actual.pendingReserveUtil, expected.pendingReserveUtil, string.concat(context, ".pendingReserveUtil"));
        assertEq(actual.value, expected.value, string.concat(context, ".value"));
        assertEq(actual.unrealizedPnl, expected.unrealizedPnl, string.concat(context, ".unrealizedPnl"));
        assertEq(actual.equity, expected.equity, string.concat(context, ".equity"));
        assertEq(actual.meetsInitialMargin, expected.meetsInitialMargin, string.concat(context, ".meetsInitialMargin"));
        assertEq(actual.liquidatable, expected.liquidatable, string.concat(context, ".liquidatable"));
        assertEq(actual.backstoppable, expected.backstoppable, string.concat(context, ".backstoppable"));
        assertEq(actual.nominalLiqFee, expected.nominalLiqFee, string.concat(context, ".nominalLiqFee"));
        assertEq(actual.payableLiqFee, expected.payableLiqFee, string.concat(context, ".payableLiqFee"));
    }

    function assertEq(Claim memory actual, Claim memory expected) internal pure {
        assertEq(actual, expected, "Claim");
    }

    function assertEq(Claim memory actual, Claim memory expected, string memory context) internal pure {
        assertEq(actual.originalAmount, expected.originalAmount, string.concat(context, ".originalAmount"));
        assertEq(actual.currentAmount, expected.currentAmount, string.concat(context, ".currentAmount"));
        assertEq(actual.recipient, expected.recipient, string.concat(context, ".recipient"));
        assertEq(actual.createdAt, expected.createdAt, string.concat(context, ".createdAt"));
        assertEq(uint8(actual.status), uint8(expected.status), string.concat(context, ".status"));
        assertEq(actual.paused, expected.paused, string.concat(context, ".paused"));
    }

    function assertEq(ExitRateLimit memory actual, ExitRateLimit memory expected) internal pure {
        assertEq(actual, expected, "ExitRateLimit");
    }

    function assertEq(ExitRateLimit memory actual, ExitRateLimit memory expected, string memory context) internal pure {
        assertEq(actual.capacity, expected.capacity, string.concat(context, ".capacity"));
        assertEq(actual.available, expected.available, string.concat(context, ".available"));
        assertEq(actual.refillPerSecond, expected.refillPerSecond, string.concat(context, ".refillPerSecond"));
        assertEq(actual.lastUpdated, expected.lastUpdated, string.concat(context, ".lastUpdated"));
    }

    function assertEq(BalanceDelta actual, BalanceDelta expected) internal pure {
        assertEq(actual, expected, "BalanceDelta");
    }

    function assertEq(BalanceDelta actual, BalanceDelta expected, string memory context) internal pure {
        assertEq(actual.amount0(), expected.amount0(), string.concat(context, ".amount0"));
        assertEq(actual.amount1(), expected.amount1(), string.concat(context, ".amount1"));
    }

    function assertEq(MarginRatios.Ratios memory actual, MarginRatios.Ratios memory expected) internal pure {
        assertEq(actual, expected, "Ratios");
    }

    function assertEq(
        MarginRatios.Ratios memory actual,
        MarginRatios.Ratios memory expected,
        string memory context
    )
        internal
        pure
    {
        assertEq(actual.init, expected.init, string.concat(context, ".init"));
        assertEq(actual.liq, expected.liq, string.concat(context, ".liq"));
        assertEq(actual.backstop, expected.backstop, string.concat(context, ".backstop"));
    }

    function assertMakerMarginRatios(
        MarginRatios module,
        MarginRatios.Ratios memory expected,
        string memory context
    )
        internal
        view
    {
        (uint24 init, uint24 liq, uint24 backstop) = module.makerMarginRatios();
        assertEq(MarginRatios.Ratios(init, liq, backstop), expected, string.concat("maker: ", context));
    }

    function assertTakerMarginRatios(
        MarginRatios module,
        MarginRatios.Ratios memory expected,
        string memory context
    )
        internal
        view
    {
        (uint24 init, uint24 liq, uint24 backstop) = module.takerMarginRatios();
        assertEq(MarginRatios.Ratios(init, liq, backstop), expected, string.concat("taker: ", context));
    }

    function assertRateLimit(IWithdrawalController controller, ExitRateLimit memory expected) internal view {
        ExitRateLimit memory actual;
        (actual.capacity, actual.available, actual.refillPerSecond, actual.lastUpdated) = controller.rateLimit();
        assertEq(actual, expected);
    }

    /// @dev A newly queued payout retains its full amount and recipient until a later claim action.
    function assertPendingClaim(
        IWithdrawalController controller,
        uint256 claimId,
        uint128 amount,
        address recipient
    )
        internal
        view
    {
        Claim memory actual;
        (
            actual.originalAmount,
            actual.currentAmount,
            actual.recipient,
            actual.createdAt,
            actual.status,
            actual.paused
        ) = controller.claims(claimId);
        assertEq(actual, Claim(amount, amount, recipient, uint48(block.timestamp), ClaimStatus.Pending, false));
    }

    /// @dev Applicable pending amounts must be zero immediately after settling a taker.
    function assertTakerSettled(IPerp market, uint256 posId) internal view returns (PositionPreview memory preview) {
        preview = market.previewPosition(posId);
        assertEq(preview.pendingFunding, 0, "taker.pendingFunding");
        assertEq(preview.pendingUtil, 0, "taker.pendingUtil");
        assertEq(preview.pendingReserveUtil, 0, "taker.pendingReserveUtil");
    }

    /// @dev Applicable pending amounts must be zero immediately after settling a maker.
    function assertMakerSettled(IPerp market, uint256 posId) internal view returns (PositionPreview memory preview) {
        preview = market.previewPosition(posId);
        assertEq(preview.pendingFunding, 0, "maker.pendingFunding");
        assertEq(preview.pendingLpFees, 0, "maker.pendingLpFees");
    }
}
