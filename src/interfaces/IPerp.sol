// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "./modules/IFees.sol";
import {IFunding} from "./modules/IFunding.sol";
import {IPricing} from "./modules/IPricing.sol";
import {IPriceImpact} from "./modules/IPriceImpact.sol";
import {IMarginRatios} from "./modules/IMarginRatios.sol";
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
} from "../libraries/Structs.sol";

/// @title IPerp
/// @notice A single perp market: its roles, its read surface, its governed configuration, and the maker and
/// taker entry points.
interface IPerp {
    /*//////////////////////////////////////////////////////////////////////////
                                      EVENTS
    //////////////////////////////////////////////////////////////////////////*/
    /// @dev Position actions emit touch/risk logs before lifecycle logs, then *Liquidated if applicable.
    /// MarginTransferred, SwapFeesRemovedFromMargin and UtilizationReserveRemovedFromMargin occur at their
    /// accounting step: deposits precede swaps, withdrawals follow fee removal, and liquidation-fee payouts
    /// follow *Liquidated. The last totalMargin-bearing log carries the position action's final totalMargin.
    /// Taker utilization and maker funding-correction checkpoints reset to current market cumulatives.
    event Abdicate(bytes4 indexed selector);

    event BadDebtAccounted(uint256 badDebt, uint256 insuranceConsumed, uint256 insuranceAfter, uint128 badDebtAfter);

    event BeaconRecoveryUsed(address indexed oldBeacon, address indexed newBeacon);

    event CapacityUpdated(Capacity cap);

    event CreatorFeesCollected(uint256 amount, address recipient);

    event CumulativesAccrued(Cumulatives cumls);

    event Donated(address donor, uint128 amount, uint128 badDebt, uint80 insurance);

    event LossSocialized(uint256 originalAmount, uint256 feeCharged, uint128 badDebtAfter);

    /// @dev lpFees is the combined swap-LP and utilization credit settled into margin. Inventory, margin, liquidity
    /// and funding checkpoints are post-action levels.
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

    /// @dev lpFees and post-action levels follow MakerAdjusted; delta is the preserved inventory.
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

    /// @dev Zero margin, liquidity and checkpoints after deletion; delta retains closing inventory.
    /// lpFees follows MakerAdjusted.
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

    /// @dev Post-convert position levels; liquidity and maker funding checkpoints are zero.
    /// lpFees follows MakerAdjusted.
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

    event MakerLiquidated(uint256 indexed posId, address indexed feeRecipient, uint128 liquidityAmount, uint256 liqFee);

    /// @dev Atomic range rewrite on an existing maker; same posId, no mint.
    event MakerMoved(
        uint256 posId,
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

    /// @dev owner is the recorded holder. Inventory and funding checkpoints are post-open levels. The posted margin
    /// and admission mark are in the same call's MarginTransferred and RatesAndEmasRefreshed.
    event MakerOpened(
        uint256 indexed posId,
        address indexed owner,
        uint128 margin,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint256 markPrice,
        BalanceDelta delta,
        int256 lastCumlFundingX96,
        MakerFunding lastCumlFunding
    );

    event MarginTransferred(int128 marginDelta, uint128 totalMargin);

    event OpenInterestUpdated(OpenInterest oi);

    event PermissionlessDonationsEnabledSet(bool enabled);

    event PhysicalCapacityUpdated(PhysicalCapacity physicalCap);

    // Canonical ownership-indexing event, emitted on every ownership transition: open (zero -> holder),
    // full close and full liquidation (owner -> zero), and backstop reassignment (owner -> recipient).
    event PositionOwnerUpdated(uint256 indexed posId, address indexed oldOwner, address indexed newOwner);

    event ProtocolFeesCollected(uint256 amount, address recipient);

    event ProtocolFeeSynced(uint256 protocolFee);

    /// @dev `index` is the beacon index the touch used, which composite beacons compose live; `lastMark` stays on
    /// `rates`.
    event RatesAndEmasRefreshed(Rates rates, PricePair spots, PricePair emas);

    event SetBeacon(address indexed beacon);

    event SetEmaWindow(uint24 emaWindow);

    event SetFeesModule(address indexed fees);

    event SetFundingModule(address indexed funding);

    event SetGovernor(address indexed governor);

    event SetLatency(uint32 latency);

    event SetMarginRatiosModule(address indexed marginRatios);

    event SetPriceImpactModule(address indexed priceImpact);

    event SetPricingModule(address indexed pricing);

    event SetTvlCap(uint256 tvlCap);

    event SetWithdrawalController(address indexed controller);

    event SurplusRecovered(address indexed recipient, uint256 amount);

    /// @dev Publishes totalMargin after swap-fee removal; see the position-action emit order above.
    event SwapFeesRemovedFromMargin(uint256 feeAmount, uint128 totalMargin);

    /// @dev Emitted when a taker adjustment or partial liquidation moves quote from the position's delta into its
    /// margin so admission counts a loss that a favourable fill could otherwise net out (PerpLogic._foldedQuote).
    /// `amount` is added to margin and subtracted from the quote leg: negative for a folded loss, positive for a
    /// flip whose closed leg realized a gain. Equity is unchanged.
    event QuoteFolded(uint256 posId, int256 amount);

    /// @dev sr.delta is the swap change; delta, margin and funding checkpoint are post-action position levels.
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

    /// @dev Inventory, margin and funding checkpoint are post-backstop levels.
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

    /// @dev sr.delta is the swap change; delta retains closing inventory, including written-off liquidation dust.
    /// Margin and funding checkpoint are zero after deletion.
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

    event TakerLiquidated(uint256 indexed posId, address indexed feeRecipient, uint128 perpAmount, uint256 liqFee);

    /// @dev owner is the recorded holder; margin is the posted collateral, stored net of sr.totalFeeAmt. sr.delta
    /// is the new inventory, and the funding checkpoint is the post-open level.
    event TakerOpened(
        uint256 indexed posId, address indexed owner, uint128 margin, SwapResult sr, int256 lastCumlFundingX96
    );

    event TickDeleted(int24 tick);

    event TickInitialized(int24 tick, int256 cumlFundingOppX96, int256 cumlFundingDivSqrtPOppX192);

    event TicksCrossed(int24 startingTick, int24 endingTick, bool zeroForOne);

    /// @dev Maker amounts are allocation budgets before per-segment fee-growth rounding.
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

    event UtilizationReserveRealized(
        uint256 indexed posId, uint256 amount, uint256 badDebtRepaid, uint256 insuranceCredited
    );

    /// @dev Publishes totalMargin after finalized reserve credit; see the position-action emit order above.
    event UtilizationReserveRemovedFromMargin(uint256 amount, uint128 totalMargin);

    /*//////////////////////////////////////////////////////////////////////////
                                 MARKET STATE VIEW
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice The market's accounted USDC custody: totalMargin plus the insurance/creator/protocol fee
    /// buckets. Fresh ingress is admitted only while this stays within the market's TVL hard cap. Escrowed
    /// claims are treated as already exited, and raw USDC transfers are never counted.
    function accountedTvl() external view returns (uint256 tvl);

    /// @notice Current strict-band closing capacity for utilization fees; not an open-interest limit.
    function capacity() external view returns (Capacity memory);

    /// @notice The market's cumulative funding and utilization accumulators.
    function cumulatives() external view returns (Cumulatives memory);

    /// @notice The EMA window in seconds: the decay timescale for the index and AMM-price EMAs.
    function emaWindow() external view returns (uint24);

    /// @notice The market's insurance, creator-fee, and protocol-fee buckets.
    function feeFund() external view returns (FeeFund memory);

    /// @notice The aggregate fractional funding base, live maker inventory, and maker liquidity ledgers.
    function fundingState() external view returns (FundingState memory);

    /// @notice The market's delayed authority: loosens withdrawal protections and rotates the controller.
    function governor() external view returns (address);

    /// @notice The max beacon-observation age in seconds; older observations make accrual revert as stale.
    function latency() external view returns (uint32);

    /// @notice The stored (unsettled) maker state of a position; zero-valued for taker positions.
    /// @param posId The position to read.
    function makerDetails(uint256 posId) external view returns (Maker memory);

    /// @notice The trusted module set parameterizing this market.
    function modules() external view returns (Modules memory);

    /// @notice The next position id to be minted.
    function nextPosId() external view returns (uint256);

    /// @notice The market's open interest.
    function openInterest() external view returns (OpenInterest memory);

    /// @notice The market owner - the withdrawal controller's guardian and the recipient of reduced claims.
    function owner() external view returns (address);

    /// @notice When false (the default), only the market owner may donate; when true, anyone may.
    function permissionlessDonationsEnabled() external view returns (bool);

    /// @notice The perp amounts the pool can physically execute in each closing direction, floored to whole
    /// atoms and saturating at uint128. Each side's open interest must stay within it after every pool
    /// mutation, independently of utilization-fee eligibility.
    /// @dev V4 rounds each swap segment in the pool's favour: shortClose can exceed fillable buy depth by a
    /// few atoms (growing with swap count); longClose only understates. A full close at exact
    /// oi.short == shortClose can then revert InsufficientLiquidityToFill; retry a few atoms smaller or add
    /// a sliver of above-price liquidity. A full liquidation writes those atoms off instead.
    /// @return longClose The perp long-closing sells can execute into ranges at or below the AMM price.
    /// @return shortClose The perp short-closing buys can execute from ranges above the AMM price.
    function physicalCloseCapacity() external view returns (uint128 longClose, uint128 shortClose);

    /// @notice The key of the Uniswap V4 pool backing this market.
    function poolKey() external view returns (PoolKey memory);

    /// @notice Live state of the backing Uniswap V4 pool.
    /// @return tick The pool's current tick.
    /// @return sqrtPrice The pool's current sqrt price, scaled by 2^96.
    /// @return ammPrice The pool's current AMM price, scaled by 2^96.
    /// @return liquidity The pool's current in-range liquidity.
    function poolState() external view returns (int24 tick, uint160 sqrtPrice, uint256 ammPrice, uint128 liquidity);

    /// @notice The stored (unsettled) base state of a position.
    /// @param posId The position to read.
    function positions(uint256 posId) external view returns (Position memory);

    /// @notice Read-only settled preview of a position's current economic state: margin with pending LP fees,
    /// funding, and utilization settled to now, plus value, PnL, equity, and health flags. Uses the same lazy-accrual
    /// math the write paths settle with; raw getters above return stored (unsettled) state.
    /// @param posId The position to preview.
    function previewPosition(uint256 posId) external view returns (PositionPreview memory);

    /// @notice The protocol fee cached from the ProtocolFeeManager.
    function protocolFee() external view returns (uint256);

    /// @notice The market's funding and utilization rate state.
    function rates() external view returns (Rates memory);

    /// @notice Returns the beacon's index value, scaled by 2^96.
    /// @param beacon The address of beacon to read.
    function readBeaconIndex(IBeacon beacon) external view returns (uint128);

    /// @notice The market's aggregate margin and bad-debt accounting.
    function solvencyState() external view returns (SolvencyState memory);

    /// @notice The stored (unsettled) taker state of a position; zero-valued for maker positions.
    /// @param posId The position to read.
    function takerDetails(uint256 posId) external view returns (Taker memory);

    /// @notice Hard cap on the market's accounted TVL; fresh USDC ingress above it reverts.
    function tvlCap() external view returns (uint256);

    /// @notice Returns the strict price band cached for the current utilization-fee period.
    function utilizationBand() external view returns (UtilizationBand memory);

    /// @notice Routes accounted USDC payouts; the zero address disables routing.
    function withdrawalController() external view returns (address);

    /*//////////////////////////////////////////////////////////////////////////
                                   MAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Opens a maker position.
    /// @param params The maker's range, liquidity, and margin.
    /// @return posId The id of the newly minted position.
    function openMaker(OpenMakerParams calldata params) external returns (uint256 posId);

    /// @notice Adjusts an existing maker position's liquidity or margin. Position owner only.
    /// @param params The adjustment to apply.
    function adjustMaker(AdjustMakerParams calldata params) external;

    /// @notice Atomically rewrites an existing maker range on the same position ID. Position owner only.
    /// @param params The new range, liquidity, per-leg amount limits, margin delta, and deadline.
    function moveMaker(MoveMakerParams calldata params) external;

    /// @notice Liquidates part or all of an unhealthy maker position. Permissionless.
    /// @param posId The position to liquidate.
    /// @param liquidationFeeRecipient The recipient of the liquidation fee.
    /// @param liquidityAmount The amount of maker liquidity to remove.
    function liquidateMaker(uint256 posId, address liquidationFeeRecipient, uint128 liquidityAmount) external;

    /// @notice Takes over a maker position that has fallen below the backstop threshold by injecting margin.
    /// Permissionless.
    /// @param posId The position to backstop.
    /// @param marginIn The margin injected, capped at type(int128).max.
    /// @param positionRecipient The address the position is reassigned to.
    /// @param deadline Timestamp after which the transaction reverts.
    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient, uint64 deadline) external;

    /*//////////////////////////////////////////////////////////////////////////
                                   TAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Opens a taker position.
    /// @param params The taker's exposure and margin.
    /// @return posId The id of the newly minted position.
    function openTaker(OpenTakerParams calldata params) external returns (uint256 posId);

    /// @notice Adjusts an existing taker position's exposure or margin. Position owner only.
    /// @param params The adjustment to apply.
    function adjustTaker(AdjustTakerParams calldata params) external;

    /// @notice Liquidates part or all of an unhealthy taker position. Permissionless.
    /// @dev A full short liquidation closes at mark the atoms the pool cannot fill (see physicalCloseCapacity).
    /// @param posId The position to liquidate.
    /// @param liquidationFeeRecipient The recipient of the liquidation fee.
    /// @param perpAmount The amount of taker exposure to close.
    function liquidateTaker(uint256 posId, address liquidationFeeRecipient, uint128 perpAmount) external;

    /// @notice Takes over a taker position that has fallen below the backstop threshold by injecting margin.
    /// Permissionless.
    /// @param posId The position to backstop.
    /// @param marginIn The margin injected, capped at type(int128).max.
    /// @param positionRecipient The address the position is reassigned to.
    /// @param deadline Timestamp after which the transaction reverts.
    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient, uint64 deadline) external;

    /*//////////////////////////////////////////////////////////////////////////
                                   PERMISSIONLESS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Settles funding, utilization, and EMAs up to now. Permissionless.
    function touch() external;

    /// @notice Permanently contributes USDC to the market: bad debt is repaid first and any excess is
    /// credited to insurance.
    /// @param amount The donated amount.
    function donate(uint128 amount) external;

    /*//////////////////////////////////////////////////////////////////////////
                                   PROTOCOL FEES
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sweeps the accrued protocol fees. Callable only by an address the ProtocolFeeManager
    /// authorizes.
    /// @param recipient The payout recipient.
    function collectProtocolFees(address recipient) external;

    /// @notice Refreshes the cached protocol fee from the ProtocolFeeManager. Permissionless.
    function syncProtocolFee() external;

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sweeps the accrued creator fees. Owner only.
    /// @param recipient The payout recipient.
    function collectCreatorFees(address recipient) external;

    /// @notice Lowers the market's TVL hard cap. Owner only, immediate: capping exposure is a restriction.
    /// TVL already above the new cap only blocks fresh ingress; it never forces exits or affects payouts.
    /// @param newTvlCap The new cap; must be strictly lower than the current one.
    function lowerTvlCap(uint256 newTvlCap) external;

    /// @notice Sets the market's EMA window. Owner only, immediate. Settles the elapsed interval under the
    /// outgoing window first, so the new window only shapes EMA decay from now on.
    /// @param newEmaWindow The new EMA window in seconds; must be nonzero.
    function setEmaWindow(uint24 newEmaWindow) external;

    /// @notice Sets the market's max accepted beacon-observation age. Owner only, immediate. Does not
    /// accrue, so it stays callable while the current observation is stale - raising latency is the
    /// recovery path for a market frozen on a slow beacon.
    /// @param newLatency The new max age in seconds; 0 accepts only a same-timestamp observation.
    function setLatency(uint32 newLatency) external;

    /// @notice Opens or closes donations to addresses other than the market owner. Owner only.
    /// @param enabled True to let anyone donate.
    function setPermissionlessDonationsEnabled(bool enabled) external;

    /*//////////////////////////////////////////////////////////////////////////
                                      GOVERNOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Permanently disables a governed function for this market. Irreversible - including for
    /// abdicate itself, which freezes the abdication set forever.
    /// @param selector The selector to disable.
    function abdicate(bytes4 selector) external;

    /// @notice Migrates the market to a new index beacon. Governor only. A reverting or
    /// overflowing outgoing beacon does not block the transfer.
    /// @param newBeacon The successor beacon.
    function setBeacon(IBeacon newBeacon) external;

    /// @notice Sets the market's fees module. Governor only.
    /// @param newFees The successor fees module.
    function setFeesModule(IFees newFees) external;

    /// @notice Sets the market's funding module. Governor only.
    /// @param newFunding The successor funding module.
    function setFundingModule(IFunding newFunding) external;

    /// @notice Hands this market's delayed authority to a successor governor.
    /// @param newGovernor The successor governor; may not be the zero address.
    function setGovernor(address newGovernor) external;

    /// @notice Sets the market's margin-ratios module. Governor only.
    /// @param newMarginRatios The successor margin-ratios module.
    function setMarginRatiosModule(IMarginRatios newMarginRatios) external;

    /// @notice Sets the market's price-impact module. Governor only.
    /// @param newPriceImpact The successor price-impact module.
    function setPriceImpactModule(IPriceImpact newPriceImpact) external;

    /// @notice Sets the market's pricing module. Governor only.
    /// @param newPricing The successor pricing module.
    function setPricingModule(IPricing newPricing) external;

    /// @notice Sets the market's TVL hard cap. Raises only happen through the governor; the owner lowers
    /// immediately via lowerTvlCap.
    /// @param newTvlCap The new cap.
    function setTvlCap(uint256 newTvlCap) external;

    /// @notice Rotates the market's withdrawal controller. New payouts route through the new controller;
    /// the old one keeps custody of its pending claims, which stay releasable there under its own guardian
    /// and governor, so no claim migration is required.
    /// @param newController The successor controller; the zero address disables payout routing.
    function setWithdrawalController(address newController) external;

    /// @notice Claims all unaccounted USDC for `recipient`, bypassing the withdrawal controller.
    /// @dev Reverts with NoSurplus when balance <= accountedTvl. Accounting is unchanged.
    function claimSurplus(address recipient) external returns (uint256 amount);
}
