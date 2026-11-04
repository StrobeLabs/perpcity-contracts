// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IBeacon } from "@strobe/beacons/src/interfaces/IBeacon.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import {
    UtilizationBand,
    AdjustMakerParams,
    AdjustTakerParams,
    Capacity,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    Modules,
    MoveMakerParams,
    OpenInterest,
    OpenMakerParams,
    OpenTakerParams,
    PhysicalCapacity,
    Position,
    PositionPreview,
    PricePair,
    Rates,
    SolvencyState,
    SwapResult,
    Taker
} from "./../libraries/Structs.sol";
import { IProtocolFeeManager } from "./IProtocolFeeManager.sol";
import { IFees } from "./modules/IFees.sol";
import { IFunding } from "./modules/IFunding.sol";
import { IMarginRatios } from "./modules/IMarginRatios.sol";
import { IPriceImpact } from "./modules/IPriceImpact.sol";
import { IPricing } from "./modules/IPricing.sol";

/// @title IPerp
/// @notice Manages one perpetual futures market, its positions, and its configuration.
/// @dev Each market is an ERC-1967 proxy backed by a dedicated Uniswap V4 pool. Users post USDC; pool currencies
/// and ERC-6909 claims are internal accounting balances. Pool operations settle through the unlock callback,
/// with returned deltas recorded as position inventory or debt.
///
/// Positions have one recorded owner and monotonically increasing IDs that are never reused. Only that owner
/// may adjust a position or receive its withdrawals and residual liquidation equity. Ownership clears on full
/// close and is reassigned only by backstopping; there are no position transfers, approvals, or receiver callbacks.
/// Instant payouts can revert if the recipient cannot receive USDC; queued payouts escrow in the controller.
/// Backstopping needs no payout to the old owner and remains an option below the backstop threshold.
///
/// Governance delays are external: the governor should be a timelock, while owner actions are immediate.
/// The owner can upgrade through UUPS `upgradeToAndCall` unless the governor abdicates that selector.
/// Upgrades must preserve storage layout, appending fields only at the end of PerpStorage.
///
/// "Accounting events" below report accrual and rates (e.g. {CumulativesAccrued}, {RatesAndEmasRefreshed}),
/// capacity and exposure (e.g. {CapacityUpdated}, {PhysicalCapacityUpdated}, {OpenInterestUpdated}), or
/// collateral, fees, and debt (e.g. {MarginTransferred}, {SwapFeesRemovedFromMargin}, {LossSocialized}).
/// The events emitted depend on the action and the accounting changes it makes.
interface IPerp {
    /*//////////////////////////////////////////////////////////////////////////
                                       EVENTS
    //////////////////////////////////////////////////////////////////////////*/
    /// @notice Emitted when a function selector is permanently disabled.
    /// @param selector The permanently disabled function selector.
    event Abdicate(bytes4 indexed selector);

    /// @notice Emitted when a negative-equity position consumes insurance and records any uncovered bad debt.
    /// @param badDebt The negative-equity shortfall before insurance coverage, in USDC decimals.
    /// @param insuranceConsumed The insurance used to cover the loss, in USDC decimals.
    /// @param insuranceAfter The remaining insurance balance in USDC decimals.
    /// @param badDebtAfter The outstanding bad debt after this accounting step, in USDC decimals.
    event BadDebtAccounted(uint256 badDebt, uint256 insuranceConsumed, uint256 insuranceAfter, uint128 badDebtAfter);

    /// @notice Emitted when beacon migration accrues using the incoming index because the outgoing observation is
    /// unreadable or invalid.
    ///
    /// @param oldBeacon The outgoing beacon whose observation could not be used.
    /// @param newBeacon The new trusted index oracle.
    event BeaconRecoveryUsed(address indexed oldBeacon, address indexed newBeacon);

    /// @notice Emitted when strict-band utilization capacity is refreshed.
    /// @param cap The strict-band long and short closing capacity, in perp atoms.
    event CapacityUpdated(Capacity cap);

    /// @notice Emitted when accrued creator fees are released through the payout route.
    /// @param amount The amount in USDC decimals.
    /// @param recipient The USDC recipient.
    event CreatorFeesCollected(uint256 amount, address recipient);

    /// @notice Emitted when elapsed funding and utilization cumulatives are stored.
    /// @param cumls The market cumulatives used for settlement.
    event CumulativesAccrued(Cumulatives cumls);

    /// @notice Emitted when a donation repays bad debt and credits any remainder to insurance.
    /// @param donor The address providing the donated USDC.
    /// @param amount The amount in USDC decimals.
    /// @param badDebt The outstanding bad debt after the donation, in USDC decimals.
    /// @param insurance The resulting insurance balance in USDC decimals.
    event Donated(address donor, uint128 amount, uint128 badDebt, uint80 insurance);

    /// @notice Emitted when an outgoing claim is reduced to repay bad debt.
    /// @param originalAmount The USDC claim before the haircut.
    /// @param feeCharged The USDC amount deducted to repay bad debt.
    /// @param badDebtAfter The outstanding bad debt after this accounting step, in USDC decimals.
    event LossSocialized(uint256 originalAmount, uint256 feeCharged, uint128 badDebtAfter);

    /// @notice Emitted when maker liquidity or margin is adjusted without closing or converting the position.
    /// @dev lpFees combines swap-LP and utilization credit; fields after it are post-action levels.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param liquidityDelta The voluntary liquidity change; zero on liquidation, whose removal is in MakerLiquidated.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param lpFees The combined swap-LP and utilization earnings settled, in USDC decimals.
    /// @param delta The signed perp and USD accounting balances.
    /// @param margin The available position margin in USDC decimals.
    /// @param liquidity The position's remaining range liquidity.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    /// @param lastCumlFunding The maker range-funding checkpoints.
    event MakerAdjusted(
        uint256 indexed posId,
        address indexed owner,
        int128 marginDelta,
        int128 liquidityDelta,
        int256 funding,
        uint256 lpFees,
        BalanceDelta delta,
        uint128 margin,
        uint128 liquidity,
        int256 lastCumlFundingX96,
        MakerFunding lastCumlFunding
    );

    /// @notice Emitted when margin is added to restore a maker position for its backstop recipient.
    /// @dev As MakerAdjusted: fields after lpFees are post-action levels.
    /// @param posId The position ID.
    /// @param marginIn The USDC margin supplied by the backstopper.
    /// @param posRecipient The position owner after the backstop.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param lpFees The combined swap-LP and utilization earnings settled, in USDC decimals.
    /// @param margin The available position margin in USDC decimals.
    /// @param delta The signed perp and USD accounting balances.
    /// @param liquidity The retained maker liquidity.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    /// @param lastCumlFunding The maker range-funding checkpoints.
    event MakerBackstopped(
        uint256 indexed posId,
        uint128 marginIn,
        address posRecipient,
        int256 funding,
        uint256 lpFees,
        uint128 margin,
        BalanceDelta delta,
        uint128 liquidity,
        int256 lastCumlFundingX96,
        MakerFunding lastCumlFunding
    );

    /// @notice Emitted when all maker liquidity and remaining exposure are closed.
    /// @dev As MakerAdjusted; delta is the closing inventory and the other levels are zero.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param liquidityDelta The voluntary liquidity change; zero on liquidation, whose removal is in MakerLiquidated.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param lpFees The combined swap-LP and utilization earnings settled, in USDC decimals.
    /// @param delta The signed perp and USD accounting balances.
    /// @param margin The available position margin in USDC decimals.
    /// @param liquidity Zero after the maker position closes.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    /// @param lastCumlFunding The maker range-funding checkpoints.
    event MakerClosed(
        uint256 indexed posId,
        address indexed owner,
        int128 marginDelta,
        int128 liquidityDelta,
        int256 funding,
        uint256 lpFees,
        BalanceDelta delta,
        uint128 margin,
        uint128 liquidity,
        int256 lastCumlFundingX96,
        MakerFunding lastCumlFunding
    );

    /// @notice Emitted when removing all maker liquidity leaves residual taker exposure.
    /// @dev As MakerAdjusted; liquidity and the maker funding checkpoint are zero after conversion.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param liquidityDelta The voluntary liquidity change; zero on liquidation, whose removal is in MakerLiquidated.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param lpFees The combined swap-LP and utilization earnings settled, in USDC decimals.
    /// @param delta The signed perp and USD accounting balances.
    /// @param margin The available position margin in USDC decimals.
    /// @param liquidity Zero after conversion to a taker.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    /// @param lastCumlFunding The maker range-funding checkpoints.
    event MakerConverted(
        uint256 indexed posId,
        address indexed owner,
        int128 marginDelta,
        int128 liquidityDelta,
        int256 funding,
        uint256 lpFees,
        BalanceDelta delta,
        uint128 margin,
        uint128 liquidity,
        int256 lastCumlFundingX96,
        MakerFunding lastCumlFunding
    );

    /// @notice Emitted after a maker liquidation records its lifecycle change and fee.
    /// @param posId The position ID.
    /// @param feeRecipient The liquidation-fee recipient.
    /// @param liquidityAmount The maker liquidity to liquidate.
    /// @param liqFee The capped liquidation fee before any bad-debt payout haircut, in USDC decimals.
    event MakerLiquidated(uint256 indexed posId, address indexed feeRecipient, uint128 liquidityAmount, uint256 liqFee);

    /// @notice Emitted when a maker range is replaced on the same position ID.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param oldTickLower The previous range's lower tick.
    /// @param oldTickUpper The previous range's upper tick.
    /// @param newTickLower The replacement range's lower tick.
    /// @param newTickUpper The replacement range's upper tick.
    /// @param oldLiquidity The previous maker liquidity.
    /// @param newLiquidity The replacement maker liquidity.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param lpFees The combined swap-LP and utilization earnings settled, in USDC decimals.
    event MakerMoved(
        uint256 indexed posId,
        address indexed owner,
        int24 oldTickLower,
        int24 oldTickUpper,
        int24 newTickLower,
        int24 newTickUpper,
        uint128 oldLiquidity,
        uint128 newLiquidity,
        int128 marginDelta,
        int256 funding,
        uint256 lpFees
    );

    /// @notice Emitted when a maker position is opened.
    /// @dev owner is the holder; margin and mark are in this call's MarginTransferred and RatesAndEmasRefreshed.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param tickLower The lower tick of the maker range.
    /// @param tickUpper The upper tick of the maker range.
    /// @param liquidity The initial range liquidity.
    /// @param delta The signed perp and USD accounting balances.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    /// @param lastCumlFunding The maker range-funding checkpoints.
    event MakerOpened(
        uint256 indexed posId,
        address indexed owner,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        BalanceDelta delta,
        int256 lastCumlFundingX96,
        MakerFunding lastCumlFunding
    );

    /// @notice Emitted when a signed margin transfer updates active collateral. Skipped for zero deltas.
    /// A negative marginDelta is the gross claim, paid net of any LossSocialized haircut.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param totalMargin The active collateral after this accounting step, in USDC decimals.
    event MarginTransferred(int128 marginDelta, uint128 totalMargin);

    /// @notice Emitted when taker open interest changes.
    /// @param oi The updated long and short taker open interest, in perp atoms.
    event OpenInterestUpdated(OpenInterest oi);

    /// @notice Emitted when the owner changes donation permissions.
    /// @param enabled Whether anyone may donate.
    event PermissionlessDonationsEnabledSet(bool enabled);

    /// @notice Emitted when the physical closing-capacity ledger changes.
    /// @param physicalCap The updated long-close and short-close capacity, scaled by 2^64.
    event PhysicalCapacityUpdated(PhysicalCapacity physicalCap);

    /// @notice Emitted when a position opens, closes, is fully liquidated, or changes owner through a backstop.
    /// @param posId The position ID.
    /// @param oldOwner The previously recorded owner; zero on opening.
    /// @param newOwner The new owner; zero on closing.
    event PositionOwnerUpdated(uint256 indexed posId, address indexed oldOwner, address indexed newOwner);

    /// @notice Emitted when accrued protocol fees are released through the payout route.
    /// @param amount The amount in USDC decimals.
    /// @param recipient The USDC recipient.
    event ProtocolFeesCollected(uint256 amount, address recipient);

    /// @notice Emitted when the market refreshes its cached protocol fee.
    /// @param protocolFee The protocol swap-fee rate, scaled by 1e6.
    event ProtocolFeeSynced(uint256 protocolFee);

    /// @notice Emitted when market rates, EMAs, and the cached mark are refreshed.
    /// @dev index is the observation used for this refresh; a composite beacon can change its live value without
    /// emitting its own update event.
    /// @param rates The refreshed rates, cached mark, and timestamp.
    /// @param index The beacon index, scaled by 2^96.
    /// @param emas The AMM-price and index EMAs, scaled by 2^96.
    event RatesAndEmasRefreshed(Rates rates, uint128 index, PricePair emas);

    /// @notice Emitted when the governor changes the index beacon.
    /// @param beacon The index oracle to read.
    event SetBeacon(address indexed beacon);

    /// @notice Emitted when the owner changes the EMA decay timescale.
    /// @param emaWindow The EMA decay timescale in seconds.
    event SetEmaWindow(uint24 emaWindow);

    /// @notice Emitted when the governor changes the fees module.
    /// @param fees The new fees module.
    event SetFeesModule(address indexed fees);

    /// @notice Emitted when the governor changes the funding module.
    /// @param funding The new funding module.
    event SetFundingModule(address indexed funding);

    /// @notice Emitted when the delayed market authority changes.
    /// @param governor The new delayed market authority.
    event SetGovernor(address indexed governor);

    /// @notice Emitted when the owner changes the maximum accepted observation age.
    /// @param latency The maximum observation age in seconds.
    event SetLatency(uint32 latency);

    /// @notice Emitted when the governor changes the margin-ratios module.
    /// @param marginRatios The new margin-ratios module.
    event SetMarginRatiosModule(address indexed marginRatios);

    /// @notice Emitted when the governor changes the price-impact module.
    /// @param priceImpact The new price-impact module.
    event SetPriceImpactModule(address indexed priceImpact);

    /// @notice Emitted when the governor changes the pricing module.
    /// @param pricing The trusted pricing module.
    event SetPricingModule(address indexed pricing);

    /// @notice Emitted when the accounted-TVL cap changes.
    /// @param tvlCap The new accounted-TVL cap in USDC decimals.
    event SetTvlCap(uint256 tvlCap);

    /// @notice Emitted when the governor changes the payout controller.
    /// @param controller The new payout controller; zero disables routing.
    event SetWithdrawalController(address indexed controller);

    /// @notice Emitted when unaccounted USDC is recovered.
    /// @param recipient The USDC recipient.
    /// @param amount The amount in USDC decimals.
    event SurplusRecovered(address indexed recipient, uint256 amount);

    /// @notice Emitted when finalized fee-fund claims are removed from active collateral.
    /// @dev Publishes totalMargin after swap-fee removal; the last total-margin event in an action carries its
    /// final total.
    ///
    /// @param feeAmount The finalized fee-fund amount removed, in USDC decimals.
    /// @param totalMargin The active collateral after this accounting step, in USDC decimals.
    event SwapFeesRemovedFromMargin(uint256 feeAmount, uint128 totalMargin);

    /// @notice Emitted when quote balance is moved into settled margin without changing equity.
    /// @dev Negative amounts realize losses for admission; side flips can also realize gains.
    ///
    /// @param posId The position ID.
    /// @param amount The signed USDC-decimal amount added to margin and subtracted from the quote leg.
    event QuoteFolded(uint256 indexed posId, int256 amount);

    /// @notice Emitted when a taker adjustment leaves an open position.
    /// @dev sr.delta is the swap's change; fields after utilFees are post-action levels.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param sr The swap balances, fees, and final AMM price.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param utilFees The total taker utilization payment settled, in USDC decimals.
    /// @param delta The signed perp and USD accounting balances.
    /// @param margin The available position margin in USDC decimals.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    event TakerAdjusted(
        uint256 indexed posId,
        address indexed owner,
        int128 marginDelta,
        SwapResult sr,
        int256 funding,
        uint256 utilFees,
        BalanceDelta delta,
        uint128 margin,
        int256 lastCumlFundingX96
    );

    /// @notice Emitted when margin is added to restore a taker position for its backstop recipient.
    /// @dev Fields after utilFees are post-action levels.
    /// @param posId The position ID.
    /// @param marginIn The USDC margin supplied by the backstopper.
    /// @param posRecipient The position owner after the backstop.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param utilFees The total taker utilization payment settled, in USDC decimals.
    /// @param delta The signed perp and USD accounting balances.
    /// @param margin The available position margin in USDC decimals.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    event TakerBackstopped(
        uint256 indexed posId,
        uint128 marginIn,
        address posRecipient,
        int256 funding,
        uint256 utilFees,
        BalanceDelta delta,
        uint128 margin,
        int256 lastCumlFundingX96
    );

    /// @notice Emitted when all taker exposure is closed.
    /// @dev As TakerAdjusted; delta is the closing inventory including written-off dust, other levels are zero.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param sr The swap balances, fees, and final AMM price.
    /// @param funding The signed funding payment settled; positive amounts are owed by the position.
    /// @param utilFees The total taker utilization payment settled, in USDC decimals.
    /// @param delta The signed perp and USD accounting balances.
    /// @param margin The available position margin in USDC decimals.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    event TakerClosed(
        uint256 indexed posId,
        address indexed owner,
        int128 marginDelta,
        SwapResult sr,
        int256 funding,
        uint256 utilFees,
        BalanceDelta delta,
        uint128 margin,
        int256 lastCumlFundingX96
    );

    /// @notice Emitted after a taker liquidation records its lifecycle change and fee.
    /// @param posId The position ID.
    /// @param feeRecipient The liquidation-fee recipient.
    /// @param perpAmount The absolute perp amount to liquidate.
    /// @param liqFee The capped liquidation fee before any bad-debt payout haircut, in USDC decimals.
    event TakerLiquidated(uint256 indexed posId, address indexed feeRecipient, uint128 perpAmount, uint256 liqFee);

    /// @notice Emitted when a taker position is opened.
    /// @dev Stored margin is the logged deposit minus sr.totalFeeAmt.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param margin The posted margin before swap fees, in USDC decimals.
    /// @param sr The swap balances, fees, and final AMM price.
    /// @param lastCumlFundingX96 The position's funding checkpoint, scaled by 2^96.
    event TakerOpened(
        uint256 indexed posId,
        address indexed owner,
        uint128 margin,
        SwapResult sr,
        int256 lastCumlFundingX96
    );

    /// @notice Emitted when an unused tick's market accounting checkpoints are deleted.
    /// @param tick The tick whose market accounting checkpoints are changed.
    event TickDeleted(int24 tick);

    /// @notice Emitted when a tick's market funding checkpoints are initialized.
    /// @param tick The tick whose market accounting checkpoints are changed.
    /// @param cumlFundingOppX96 The tick's opposite-side funding checkpoint, scaled by 2^96.
    /// @param cumlFundingDivSqrtPOppX192 The tick's opposite-side inverse-price funding integral, scaled by 2^192.
    event TickInitialized(int24 tick, int256 cumlFundingOppX96, int256 cumlFundingDivSqrtPOppX192);

    /// @notice Emitted when a swap's tick traversal is replayed for accounting.
    /// @param startingTick The tick before the swap.
    /// @param endingTick The pool tick after the swap.
    /// @param zeroForOne Whether the swap sells perps for USD.
    event TicksCrossed(int24 startingTick, int24 endingTick, bool zeroForOne);

    /// @notice Emitted when elapsed utilization fees are allocated between maker rewards and reserve.
    /// @dev Maker amounts are allocation budgets before per-segment fee-growth rounding.
    /// @param longOi The long taker open interest, in perp atoms.
    /// @param shortOi The short taker open interest, in perp atoms.
    /// @param longCapacity The eligible long-closing capacity, in perp atoms.
    /// @param shortCapacity The eligible short-closing capacity, in perp atoms.
    /// @param longMakerReward The long-side maker reward budget, in USDC decimals.
    /// @param shortMakerReward The short-side maker reward budget, in USDC decimals.
    /// @param longReserveFee The long-side reserve allocation, in USDC decimals.
    /// @param shortReserveFee The short-side reserve allocation, in USDC decimals.
    event UtilizationAccrued(
        uint128 longOi,
        uint128 shortOi,
        uint128 longCapacity,
        uint128 shortCapacity,
        uint256 longMakerReward,
        uint256 shortMakerReward,
        uint256 longReserveFee,
        uint256 shortReserveFee
    );

    /// @notice Emitted when a taker's accrued reserve fee repays bad debt and credits insurance.
    /// @param posId The position ID.
    /// @param amount The amount in USDC decimals.
    /// @param badDebtRepaid The reserve amount applied to bad debt, in USDC decimals.
    /// @param insuranceCredited The reserve amount credited to insurance, in USDC decimals.
    event UtilizationReserveRealized(
        uint256 indexed posId,
        uint256 amount,
        uint256 badDebtRepaid,
        uint256 insuranceCredited
    );

    /// @notice Emitted when finalized utilization reserve leaves active collateral.
    /// @dev Publishes totalMargin after finalized reserve credit; the last total-margin event in an action carries
    /// its final total.
    ///
    /// @param amount The amount in USDC decimals.
    /// @param totalMargin The active collateral after this accounting step, in USDC decimals.
    event UtilizationReserveRemovedFromMargin(uint256 amount, uint128 totalMargin);

    /*//////////////////////////////////////////////////////////////////////////
                                   INITIALIZATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Initializes a new market; the factory calls it while creating the proxy.
    /// @dev Emits {SetGovernor}.
    ///
    /// Requirements:
    /// - The call must initialize an ERC-1967 proxy exactly once, and the governor must be nonzero.
    ///
    /// @param _protocolFeeManager The protocol fee manager the cached protocol fee is synced from.
    /// @param _protocolFee The initial cached protocol fee, scaled by 1e6.
    /// @param _owner The market owner.
    /// @param _governor The market's delayed authority; must be nonzero.
    /// @param _withdrawalController The accounted-payout controller; zero sends payouts directly.
    /// @param _modules The trusted module set.
    /// @param _poolKey The key of the market's dedicated Uniswap V4 pool.
    /// @param _emaWindow The EMA window in seconds.
    /// @param _latency The max beacon-observation age in seconds.
    /// @param index The initial index, scaled by 2^96.
    function initialize(
        IProtocolFeeManager _protocolFeeManager,
        uint256 _protocolFee,
        address _owner,
        address _governor,
        address _withdrawalController,
        Modules memory _modules,
        PoolKey memory _poolKey,
        uint24 _emaWindow,
        uint32 _latency,
        uint128 index
    )
        external;

    /*//////////////////////////////////////////////////////////////////////////
                                 MARKET STATE VIEW
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Returns whether a function selector has been permanently disabled for this market.
    /// @param selector The function selector to check.
    /// @return Whether `selector` is abdicated.
    function abdicated(bytes4 selector) external view returns (bool);

    /// @notice Returns accounted USDC liabilities: active collateral plus the three fee buckets.
    /// @dev Fresh ingress must fit the TVL cap. Escrowed claims have already exited, and raw USDC transfers are
    /// unaccounted.
    ///
    /// @return tvl The active collateral and fee-fund liabilities in USDC decimals.
    function accountedTvl() external view returns (uint256 tvl);

    /// @notice Current strict-band closing capacity for utilization fees; not an open-interest limit.
    /// @return The cached strict-band closing capacity in perp atoms.
    function capacity() external view returns (Capacity memory);

    /// @notice Returns the market's cumulative funding and utilization accumulators.
    /// @return The stored global accrual cumulatives.
    function cumulatives() external view returns (Cumulatives memory);

    /// @notice Returns the accounting token on the pool's perp side (currency0).
    /// @return The pool's perp accounting currency.
    function currency0() external view returns (Currency);

    /// @notice Returns the accounting token on the pool's USD side (currency1).
    /// @return The pool's USD accounting currency.
    function currency1() external view returns (Currency);

    /// @notice Returns the EMA window in seconds: the decay timescale for the index and AMM-price EMAs.
    /// @return The EMA decay timescale in seconds.
    function emaWindow() external view returns (uint24);

    /// @notice Returns the market's insurance, creator-fee, and protocol-fee buckets.
    /// @return The insurance, creator, and protocol fee balances in USDC decimals.
    function feeFund() external view returns (FeeFund memory);

    /// @notice Returns the aggregate fractional funding base, live maker inventory, and maker liquidity ledgers.
    /// @return The aggregate funded base, maker inventory, and liquidity.
    function fundingState() external view returns (FundingState memory);

    /// @notice Returns the market's delayed authority: loosens withdrawal protections and rotates the controller.
    /// @return The market's current delayed authority.
    function governor() external view returns (address);

    /// @notice Returns the guard hook attached to the market's pool.
    /// @return The shared pool guard hook.
    function hooks() external view returns (IHooks);

    /// @notice Returns the max beacon-observation age in seconds; older observations make accrual revert as stale.
    /// @return The maximum accepted observation age in seconds.
    function latency() external view returns (uint32);

    /// @notice Returns the stored (unsettled) maker state of a position; zero-valued for taker positions.
    /// @param posId The position to read.
    /// @return The stored maker range and settlement checkpoints.
    function makerDetails(uint256 posId) external view returns (Maker memory);

    /// @notice Returns the trusted module set parameterizing this market.
    /// @return The configured module set.
    function modules() external view returns (Modules memory);

    /// @notice Returns the next position ID to allocate.
    /// @return The next position ID to allocate.
    function nextPosId() external view returns (uint256);

    /// @notice Returns the market's open interest.
    /// @return The long and short taker open interest in perp atoms.
    function openInterest() external view returns (OpenInterest memory);

    /// @notice Returns the market owner - the withdrawal controller's guardian and the recipient of reduced claims.
    /// @return The current owner.
    function owner() external view returns (address);

    /// @notice Returns whether callers other than the owner may donate.
    /// @return Whether donations are open to every caller.
    function permissionlessDonationsEnabled() external view returns (bool);

    /// @notice Returns full-book closing capacity in perp atoms, floored and saturated at uint128.
    /// @dev Open interest must remain within this capacity independently of utilization-fee eligibility. V4's
    /// per-segment rounding can make shortClose overstate fillable buys; longClose only understates sells.
    /// Voluntary closes require full fills. A full short liquidation may write off only the ledger's excess
    /// over the pool's remaining inventory, subject to the price-impact checks.
    /// @return longClose The ledger depth backing long-closing sells into ranges at or below the AMM price.
    /// @return shortClose The ledger depth backing short-closing buys from ranges above the AMM price.
    function physicalCloseCapacity() external view returns (uint128 longClose, uint128 shortClose);

    /// @notice Returns the id of the Uniswap V4 pool backing this market.
    /// @return The backing pool ID.
    function poolId() external view returns (PoolId);

    /// @notice Returns the key of the Uniswap V4 pool backing this market.
    /// @return The backing pool key.
    function poolKey() external view returns (PoolKey memory);

    /// @notice Live state of the backing Uniswap V4 pool.
    /// @return tick The pool's current tick.
    /// @return sqrtPrice The pool's current sqrt price, scaled by 2^96.
    /// @return ammPrice The pool's current AMM price, scaled by 2^96.
    /// @return liquidity The pool's current in-range liquidity.
    function poolState() external view returns (int24 tick, uint160 sqrtPrice, uint256 ammPrice, uint128 liquidity);

    /// @notice Returns the owner of a position.
    /// @param posId The position to read.
    /// @return The recorded owner; zero means the position ID is inactive.
    function positionOwner(uint256 posId) external view returns (address);

    /// @notice Returns the stored (unsettled) base state of a position.
    /// @param posId The position to read.
    /// @return The stored position balances and funding checkpoint.
    function positions(uint256 posId) external view returns (Position memory);

    /// @notice Previews a position's settled balances and risk flags.
    /// @dev Reverts with `PositionDoesNotExist` for an inactive ID. A successful preview reports risk flags, not a
    /// guarantee that a subsequent action will execute. Uses the write paths' lazy-accrual math without storing
    /// settlement; raw getters return unsettled state.
    ///
    /// @param posId The position to preview.
    /// @return The current settled preview, including pending fees and risk flags.
    function previewPosition(uint256 posId) external view returns (PositionPreview memory);

    /// @notice Returns the protocol fee cached from the ProtocolFeeManager.
    /// @return The swap-volume protocol fee, scaled by 1e6.
    function protocolFee() external view returns (uint256);

    /// @notice Returns the ProtocolFeeManager the protocol fee is cached from.
    /// @return The protocol-fee configuration contract.
    function protocolFeeManager() external view returns (IProtocolFeeManager);

    /// @notice Returns the market's funding and utilization rate state.
    /// @return The cached funding and utilization rates, mark, and last-touch timestamp.
    function rates() external view returns (Rates memory);

    /// @notice Returns the beacon's index value, scaled by 2^96.
    /// @dev Rejects unreadable, stale, future-dated, or out-of-domain observations using the market's current latency.
    /// @param beacon The address of beacon to read.
    /// @return The validated beacon index, scaled by 2^96.
    function readBeaconIndex(IBeacon beacon) external view returns (uint128);

    /// @notice Returns the market's aggregate margin and bad-debt accounting.
    /// @return The stored bad debt and active margin in USDC decimals.
    function solvencyState() external view returns (SolvencyState memory);

    /// @notice Returns the stored (unsettled) taker state of a position; zero-valued for maker positions.
    /// @param posId The position to read.
    /// @return The stored taker utilization checkpoints.
    function takerDetails(uint256 posId) external view returns (Taker memory);

    /// @notice Hard cap on the market's accounted TVL; fresh USDC ingress above it reverts.
    /// @return The accounted-TVL limit in USDC decimals.
    function tvlCap() external view returns (uint256);

    /// @notice Returns the strict price band cached for the current utilization-fee period.
    /// @return The cached strict square root price bounds, scaled by 2^96.
    function utilizationBand() external view returns (UtilizationBand memory);

    /// @notice Returns the accounted-payout controller; zero disables routing.
    /// @return The configured payout controller, or zero for direct payouts.
    function withdrawalController() external view returns (address);

    /*//////////////////////////////////////////////////////////////////////////
                                   MAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Opens a maker position.
    /// @dev Emits {MakerOpened} and {PositionOwnerUpdated}, together with market-accounting events.
    ///
    /// Notes:
    /// - Anyone may fund a position for a different holder.
    ///
    /// Requirements:
    /// - The deadline must not have passed; the holder must be nonzero.
    /// - The supplied USDC margin must meet the minimum and fit int128; the caller must approve the transfer.
    /// - Admission must meet the live initial ratio using settled margin plus unrealized losses only.
    /// - The beacon must be readable, fresh, and within the allowed index range.
    /// - Liquidity must be nonzero, ticks valid, and principal amounts within the supplied limits.
    /// - The added range must provide at least one perp atom of capacity on either side after flooring X64 values;
    /// resulting open interest must remain physically covered.
    ///
    /// @param params The maker's range, liquidity, and margin.
    /// @return posId The ID of the newly opened position.
    function openMaker(OpenMakerParams calldata params) external returns (uint256 posId);

    /// @notice Adjusts an existing maker position's liquidity or margin.
    /// @dev Emits {MakerAdjusted}, {MakerClosed}, or {MakerConverted}, with accounting events and an
    /// ownership-clear event on full close.
    ///
    /// Notes:
    /// - Settles pending funding and fees before applying the action. Full closes release remaining equity through
    /// the withdrawal controller.
    /// - Withdrawals must leave the minimum margin at the withdrawal check, even if the same call later closes the
    /// position. Use zero margin delta to close and receive the residual payout.
    /// - Removing all liquidity with residual perp exposure converts to a taker; conversion requires taker initial
    /// margin, at least MIN_OPENING_MARGIN (5 USDC) even with zero margin delta, and physical capacity.
    ///
    /// Requirements:
    /// - The caller must own an active position of the requested type; the deadline must not have passed.
    /// - Any requested pool change must satisfy its amount, fee, and capacity limits.
    /// - An open residual must meet cash-backed initial margin, or be a non-withdrawing repair that creates no new
    /// exposure and leaves signed health no worse.
    ///
    /// @param params The adjustment to apply.
    function adjustMaker(AdjustMakerParams calldata params) external;

    /// @notice Atomically rewrites an existing maker range on the same position ID.
    /// @dev Emits {MakerMoved} and market-accounting events.
    ///
    /// Notes:
    /// - Settles pending funding and fees, removes the old range, and adds the replacement atomically. Coverage is
    /// checked on the final geometry.
    ///
    /// Requirements:
    /// - The caller must own an active maker position; the deadline must not have passed.
    /// - The replacement range must differ, have valid ticks and nonzero liquidity, and satisfy both legs' amount
    /// limits.
    /// - The resulting position must meet cash-backed initial margin and preserve physical closing capacity; a
    /// range change cannot use the repair exception.
    ///
    /// @param params The new range, liquidity, per-leg amount limits, margin delta, and deadline.
    function moveMaker(MoveMakerParams calldata params) external;

    /// @notice Liquidates part or all of an unhealthy maker position. Permissionless.
    /// @dev Emits the applicable position lifecycle event, then {MakerLiquidated}, and clears ownership on full close.
    ///
    /// Notes:
    /// - Fees are capped by available equity and the applicable residual-close buffer.
    /// - Eligibility does not guarantee execution: capacity, price impact, funding settlement, or USDC transfer
    /// conditions can still make the action revert.
    ///
    /// Requirements:
    /// - The position must exist and be a maker; the requested removal must be nonzero and no larger than the position.
    /// - The live liquidation gate must fail after deducting the nominal fee for the requested removal.
    /// - A partial liquidation must improve signed health at the pre-action mark.
    ///
    /// @param posId The position to liquidate.
    /// @param liquidationFeeRecipient The recipient of the liquidation fee.
    /// @param liquidityAmount The amount of maker liquidity to remove.
    function liquidateMaker(uint256 posId, address liquidationFeeRecipient, uint128 liquidityAmount) external;

    /// @notice Takes over a maker position that has fallen below the backstop threshold by injecting margin.
    /// Permissionless.
    /// @dev Emits {MakerBackstopped}; also emits {PositionOwnerUpdated} when the recipient differs from the owner.
    ///
    /// Notes:
    /// - Adds USDC in place without swapping or removing liquidity. Restoration uses full equity, unlike
    /// liquidation eligibility; meeting the floor can leave the position immediately liquidatable.
    /// - The caller cannot set an expected position: a liquidation executed first can shrink it and its equity,
    /// and this call still charges the full marginIn.
    ///
    /// Requirements:
    /// - The position must exist and be a maker; the deadline must not have passed.
    /// - The recipient must be nonzero, and margin input must fit int128 with sufficient caller allowance.
    /// - Pre-action health must be below the live backstop ratio; restored health must meet the live liquidation ratio.
    ///
    /// @param posId The position to backstop.
    /// @param marginIn The injected USDC margin, capped at type(int128).max.
    /// @param positionRecipient The address the position is reassigned to.
    /// @param deadline The latest accepted block timestamp in seconds.
    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient, uint64 deadline) external;

    /*//////////////////////////////////////////////////////////////////////////
                                   TAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Opens a taker position.
    /// @dev Emits {TakerOpened} and {PositionOwnerUpdated}, together with market-accounting events.
    ///
    /// Notes:
    /// - Anyone may fund a position for a different holder. Swap fees are deducted from the posted margin.
    ///
    /// Requirements:
    /// - The deadline must not have passed; the holder must be nonzero.
    /// - The supplied USDC margin must meet the minimum and fit int128; the caller must approve the transfer.
    /// - Admission must meet the live initial ratio using settled margin plus unrealized losses only.
    /// - The beacon must be readable, fresh, and within the allowed index range.
    /// - Perp exposure must be nonzero and the requested swap must fill completely within price, amount, and fee
    /// limits.
    /// - Both sides of taker open interest must remain within physical closing capacity.
    ///
    /// @param params The taker's exposure and margin.
    /// @return posId The ID of the newly opened position.
    function openTaker(OpenTakerParams calldata params) external returns (uint256 posId);

    /// @notice Adjusts an existing taker position's exposure or margin.
    /// @dev Emits {TakerAdjusted} or {TakerClosed}, with accounting events and an ownership-clear event on full close.
    ///
    /// Notes:
    /// - Settles pending funding and fees before applying the action. Full closes release remaining equity through
    /// the withdrawal controller.
    /// - Withdrawals must leave the minimum margin at the withdrawal check, even if the same call later closes the
    /// position. Use zero margin delta to close and receive the residual payout.
    /// - A reduce-only adjustment may neither grow absolute exposure nor flip side.
    /// - Side flips close then reopen. Amount and fee limits cover both legs; fees round independently per leg.
    /// - The caller cannot set an expected position: a partial liquidation executed first shrinks the closing leg, so
    /// the same flip delta opens a larger opposite position. To flip without this risk, close reduce-only and open a
    /// new position.
    /// - Quote folds realize selected losses into margin without changing equity; a later mark recovery does not
    /// undo them.
    ///
    /// Requirements:
    /// - The caller must own an active position of the requested type; the deadline must not have passed.
    /// - Any requested pool change must satisfy its amount, fee, and capacity limits.
    /// - An open residual must meet cash-backed initial margin, or be a non-withdrawing repair that creates no new
    /// exposure and leaves signed health no worse.
    ///
    /// @param params The adjustment to apply.
    function adjustTaker(AdjustTakerParams calldata params) external;

    /// @notice Liquidates part or all of an unhealthy taker position. Permissionless.
    /// @dev A full short liquidation closes at mark the atoms the pool cannot fill (see physicalCloseCapacity).
    /// Emits the applicable position lifecycle event, then {TakerLiquidated}, and clears ownership on full close.
    ///
    /// Notes:
    /// - Fees are capped by available equity and the applicable residual-close buffer.
    /// - Eligibility does not guarantee execution: capacity, price impact, funding settlement, or USDC transfer
    /// conditions can still make the action revert.
    ///
    /// Requirements:
    /// - The position must exist and be a taker; the requested removal must be nonzero and no larger than the position.
    /// - The live liquidation gate must fail after deducting the nominal fee for the requested removal.
    /// - A partial liquidation must improve signed health at the pre-action mark.
    ///
    /// @param posId The position to liquidate.
    /// @param liquidationFeeRecipient The recipient of the liquidation fee.
    /// @param perpAmount The amount of taker exposure to close.
    function liquidateTaker(uint256 posId, address liquidationFeeRecipient, uint128 perpAmount) external;

    /// @notice Takes over a taker position that has fallen below the backstop threshold by injecting margin.
    /// Permissionless.
    /// @dev Emits {TakerBackstopped}; also emits {PositionOwnerUpdated} when the recipient differs from the owner.
    ///
    /// Notes:
    /// - Adds USDC in place without swapping or removing liquidity. Restoration uses full equity, unlike
    /// liquidation eligibility; meeting the floor can leave the position immediately liquidatable.
    /// - The caller cannot set an expected position: a liquidation executed first can shrink it and its equity,
    /// and this call still charges the full marginIn.
    ///
    /// Requirements:
    /// - The position must exist and be a taker; the deadline must not have passed.
    /// - The recipient must be nonzero, and margin input must fit int128 with sufficient caller allowance.
    /// - Pre-action health must be below the live backstop ratio; restored health must meet the live liquidation ratio.
    ///
    /// @param posId The position to backstop.
    /// @param marginIn The injected USDC margin, capped at type(int128).max.
    /// @param positionRecipient The address the position is reassigned to.
    /// @param deadline The latest accepted block timestamp in seconds.
    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient, uint64 deadline) external;

    /*//////////////////////////////////////////////////////////////////////////
                                   PERMISSIONLESS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Settles funding, utilization, and EMAs up to now.
    /// @dev Emits {RatesAndEmasRefreshed} and {CapacityUpdated}, plus {CumulativesAccrued} and {UtilizationAccrued}
    /// when applicable.
    ///
    /// Notes:
    /// - The full elapsed interval uses the previously cached rates and mark. External beacon updates do not split
    /// accrual; keepers should touch around updates when shorter intervals are needed.
    function touch() external;

    /// @notice Permanently contributes USDC to the market: bad debt is repaid first and any excess is credited to
    /// insurance.
    /// @dev Emits {Donated}.
    /// Donations change only USDC, bad debt, and insurance accounting; they do not touch the pool.
    ///
    /// Requirements:
    /// - The caller must be the owner unless permissionless donations are enabled.
    /// - The donation must be nonzero, fit the accounted-TVL cap, and have sufficient caller allowance.
    ///
    /// @param amount The donated amount in USDC decimals.
    function donate(uint128 amount) external;

    /*//////////////////////////////////////////////////////////////////////////
                                   PROTOCOL FEES
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Releases the accrued protocol fees.
    /// @dev Emits {ProtocolFeesCollected}. Finalized fee claims are not socialized again at collection.
    ///
    /// Requirements:
    /// - The protocol-fee manager must authorize the caller.
    ///
    /// @param recipient The payout recipient.
    function collectProtocolFees(address recipient) external;

    /// @notice Refreshes the cached protocol fee from the ProtocolFeeManager. Permissionless.
    /// @dev Emits {ProtocolFeeSynced}. The fee manager is queried immediately; new fees apply to future swaps.
    function syncProtocolFee() external;

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Releases the accrued creator fees.
    /// @dev Emits {CreatorFeesCollected}. Finalized fee claims are not socialized again at collection.
    ///
    /// Requirements:
    /// - The caller must be the market owner.
    ///
    /// @param recipient The payout recipient.
    function collectCreatorFees(address recipient) external;

    /// @notice Lowers the accounted-TVL cap immediately.
    /// @dev Emits {SetTvlCap}. A cap below current TVL blocks fresh ingress without forcing exits or changing payouts.
    ///
    /// Requirements:
    /// - The caller must be the market owner.
    ///
    /// @param newTvlCap The new cap in USDC decimals; must be strictly lower than the current one.
    function lowerTvlCap(uint256 newTvlCap) external;

    /// @notice Sets the EMA decay timescale.
    /// @dev Emits {SetEmaWindow}. Settles the elapsed interval under the outgoing window before applying the new
    /// window.
    ///
    /// Requirements:
    /// - The caller must be the market owner.
    ///
    /// @param newEmaWindow The new EMA window in seconds; must be nonzero.
    function setEmaWindow(uint24 newEmaWindow) external;

    /// @notice Sets the maximum accepted beacon-observation age.
    /// @dev Emits {SetLatency}. Does not accrue, so the owner can raise latency while a stale observation blocks
    /// market actions.
    ///
    /// Requirements:
    /// - The caller must be the market owner.
    ///
    /// @param newLatency The new max age in seconds; 0 accepts only a same-timestamp observation.
    function setLatency(uint32 newLatency) external;

    /// @notice Enables or disables donations by callers other than the owner.
    /// @dev Emits {PermissionlessDonationsEnabledSet}.
    ///
    /// Requirements:
    /// - The caller must be the market owner.
    ///
    /// @param enabled True to let anyone donate.
    function setPermissionlessDonationsEnabled(bool enabled) external;

    /*//////////////////////////////////////////////////////////////////////////
                                      GOVERNOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Permanently disables a governed function for this market. Irreversible - including for abdicate
    /// itself, which freezes the abdication set forever.
    /// @dev Emits {Abdicate}.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param selector The selector to disable.
    function abdicate(bytes4 selector) external;

    /// @notice Migrates the market to a new index beacon.
    /// @dev Emits {SetBeacon}.
    ///
    /// Notes:
    /// - Validates the incoming observation first. Accrual uses a valid outgoing observation or falls back to the
    /// incoming index and emits {BeaconRecoveryUsed}.
    /// - EMAs retain their accrued history. Operators must choose compatible price scales and account for mark
    /// changes during convergence.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newBeacon The successor beacon.
    function setBeacon(IBeacon newBeacon) external;

    /// @notice Sets the market's fees module.
    /// @dev Emits {SetFeesModule}.
    ///
    /// Notes:
    /// - Accrues the elapsed interval before replacing the module, then refreshes cached rates and capacity.
    /// Modules are trusted configuration; verify compatibility off-chain.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newFees The successor fees module.
    function setFeesModule(IFees newFees) external;

    /// @notice Sets the market's funding module.
    /// @dev Emits {SetFundingModule}.
    ///
    /// Notes:
    /// - Accrues the elapsed interval before replacing the module, then refreshes cached rates and capacity.
    /// Modules are trusted configuration; verify compatibility off-chain.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newFunding The successor funding module.
    function setFundingModule(IFunding newFunding) external;

    /// @notice Hands this market's delayed authority to a successor governor.
    /// @dev Emits {SetGovernor}.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newGovernor The successor governor; may not be the zero address.
    function setGovernor(address newGovernor) external;

    /// @notice Sets the market's margin-ratios module.
    /// @dev Emits {SetMarginRatiosModule}.
    ///
    /// Notes:
    /// - Accrues the elapsed interval before replacing the module, then refreshes cached rates and capacity.
    /// Modules are trusted configuration; verify compatibility off-chain.
    /// - The governor delay must be at least the production module's ratio-update delay, so a swap cannot bypass
    /// notice to position holders.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newMarginRatios The successor margin-ratios module.
    function setMarginRatiosModule(IMarginRatios newMarginRatios) external;

    /// @notice Sets the market's price-impact module.
    /// @dev Emits {SetPriceImpactModule}.
    ///
    /// Notes:
    /// - Accrues the elapsed interval before replacing the module, then refreshes cached rates and capacity.
    /// Modules are trusted configuration; verify compatibility off-chain.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newPriceImpact The successor price-impact module.
    function setPriceImpactModule(IPriceImpact newPriceImpact) external;

    /// @notice Sets the market's pricing module.
    /// @dev Emits {SetPricingModule}.
    ///
    /// Notes:
    /// - Accrues the elapsed interval before replacing the module, then refreshes cached rates and capacity.
    /// Modules are trusted configuration; verify compatibility off-chain.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newPricing The successor pricing module.
    function setPricingModule(IPricing newPricing) external;

    /// @notice Sets the accounted-TVL cap.
    /// @dev Emits {SetTvlCap}. The governor may raise or lower it; the owner can only lower it.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newTvlCap The new cap in USDC decimals.
    function setTvlCap(uint256 newTvlCap) external;

    /// @notice Sets the controller used for future accounted payouts.
    /// @dev Emits {SetWithdrawalController}. Old claims remain under the old controller and continue resolving
    /// roles from the bound market.
    ///
    /// Notes:
    /// - The target is stored unchecked; zero disables routing.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param newController The successor controller; the zero address disables payout routing.
    function setWithdrawalController(address newController) external;

    /// @notice Recovers all unaccounted USDC for the recipient.
    /// @dev Emits {SurplusRecovered}.
    ///
    /// Notes:
    /// - Transfers only the raw USDC balance above accounted TVL, without changing liabilities or using the
    /// accounted-payout route. Reverts with `NoSurplus` if none exists.
    ///
    /// Requirements:
    /// - The caller must be the current governor and this function's selector must not be abdicated.
    ///
    /// @param recipient The USDC recipient.
    /// @return amount The unaccounted USDC transferred to the recipient.
    function claimSurplus(address recipient) external returns (uint256 amount);
}
