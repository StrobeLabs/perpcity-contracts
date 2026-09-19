// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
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
    Modules,
    OpenInterest,
    OpenMakerParams,
    OpenTakerParams,
    Position,
    PositionPreview,
    Rates,
    SolvencyState,
    Taker
} from "../libraries/Structs.sol";

/// @title IPerp
/// @notice A single perp market: its roles, its read surface, its governed configuration, and the maker and
/// taker entry points.
interface IPerp {
    /*//////////////////////////////////////////////////////////////////////////
                                 MARKET STATE VIEW
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice The market owner - the withdrawal controller's guardian and the recipient of reduced claims.
    function owner() external view returns (address);

    /// @notice The market's delayed authority: loosens withdrawal protections and rotates the controller.
    function governor() external view returns (address);

    /// @notice Routes every external USDC payout; the zero address disables routing (payouts wire directly).
    function withdrawalController() external view returns (address);

    /// @notice The next position id to be minted.
    function nextPosId() external view returns (uint256);

    /// @notice The protocol fee cached from the ProtocolFeeManager.
    function protocolFee() external view returns (uint256);

    /// @notice When false (the default), only the market owner may donate; when true, anyone may.
    function permissionlessDonationsEnabled() external view returns (bool);

    /// @notice The EMA window in seconds: the decay timescale for the index and AMM-price EMAs.
    function emaWindow() external view returns (uint24);

    /// @notice The max beacon-observation age in seconds; older observations make accrual revert as stale.
    function latency() external view returns (uint32);

    /// @notice The trusted module set parameterizing this market.
    function modules() external view returns (Modules memory);

    /// @notice The key of the Uniswap V4 pool backing this market.
    function poolKey() external view returns (PoolKey memory);

    /// @notice The stored (unsettled) base state of a position.
    /// @param posId The position to read.
    function positions(uint256 posId) external view returns (Position memory);

    /// @notice The stored (unsettled) maker state of a position; zero-valued for taker positions.
    /// @param posId The position to read.
    function makerDetails(uint256 posId) external view returns (Maker memory);

    /// @notice The stored (unsettled) taker state of a position; zero-valued for maker positions.
    /// @param posId The position to read.
    function takerDetails(uint256 posId) external view returns (Taker memory);

    /// @notice Read-only settled preview of a position's current economic state: margin with pending LP fees,
    /// funding, and utilization settled to now, plus value, PnL, equity, and health flags. Uses the same lazy-accrual
    /// math the write paths settle with; raw getters above return stored (unsettled) state.
    /// @param posId The position to preview.
    function previewPosition(uint256 posId) external view returns (PositionPreview memory);

    /// @notice The market's insurance, creator-fee, and protocol-fee buckets.
    function feeFund() external view returns (FeeFund memory);

    /// @notice The market's aggregate margin and bad-debt accounting.
    function solvencyState() external view returns (SolvencyState memory);

    /// @notice The aggregate fractional funding base, live maker inventory, and maker liquidity ledgers.
    function fundingState() external view returns (FundingState memory);

    /// @notice The market's open interest.
    function openInterest() external view returns (OpenInterest memory);

    /// @notice Current strict-band closing capacity for utilization fees; not an open-interest limit.
    function capacity() external view returns (Capacity memory);

    /// @notice Returns the strict price band cached for the current utilization-fee period.
    function utilizationBand() external view returns (UtilizationBand memory);

    /// @notice The perp amounts the pool can physically execute in each closing direction, floored to whole
    /// atoms and saturating at uint128. Each side's open interest must stay within it after every pool
    /// mutation, independently of utilization-fee eligibility.
    /// @dev V4 rounds each swap segment in the pool's favour: shortClose can exceed fillable buy depth by a
    /// few atoms (growing with swap count); longClose only understates. A full close or liquidation at exact
    /// oi.short == shortClose can then revert InsufficientLiquidityToFill; retry a few atoms smaller or add
    /// a sliver of above-price liquidity.
    /// @return longClose The perp long-closing sells can execute into ranges at or below the AMM price.
    /// @return shortClose The perp short-closing buys can execute from ranges above the AMM price.
    function physicalCloseCapacity() external view returns (uint128 longClose, uint128 shortClose);

    /// @notice The market's accounted USDC custody: totalMargin plus the insurance/creator/protocol fee
    /// buckets. Fresh ingress is admitted only while this stays within the market's TVL hard cap. Escrowed
    /// claims are treated as already exited, and raw USDC transfers are never counted.
    function accountedTvl() external view returns (uint256 tvl);

    /// @notice Hard cap on the market's accounted TVL; fresh USDC ingress above it reverts.
    function tvlCap() external view returns (uint256);

    /// @notice The market's funding and utilization rate state.
    function rates() external view returns (Rates memory);

    /// @notice The market's cumulative funding and utilization accumulators.
    function cumulatives() external view returns (Cumulatives memory);

    /// @notice Live state of the backing Uniswap V4 pool.
    /// @return tick The pool's current tick.
    /// @return sqrtPrice The pool's current sqrt price, scaled by 2^96.
    /// @return ammPrice The pool's current AMM price, scaled by 2^96.
    /// @return liquidity The pool's current in-range liquidity.
    function poolState() external view returns (int24 tick, uint160 sqrtPrice, uint256 ammPrice, uint128 liquidity);

    /// @notice Returns Beacon's index value.
    /// @param beacon The address of beacon to read.
    /// @return The index, scaled by 2^96.
    function readBeaconIndex(IBeacon beacon) external view returns (uint128);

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

    /// @notice Opens or closes donations to addresses other than the market owner. Owner only.
    /// @param enabled True to let anyone donate.
    function setPermissionlessDonationsEnabled(bool enabled) external;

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

    /// @notice Sets the market's pricing module. Governor only.
    /// @param newPricing The successor pricing module.
    function setPricingModule(IPricing newPricing) external;

    /// @notice Sets the market's funding module. Governor only.
    /// @param newFunding The successor funding module.
    function setFundingModule(IFunding newFunding) external;

    /// @notice Sets the market's fees module. Governor only.
    /// @param newFees The successor fees module.
    function setFeesModule(IFees newFees) external;

    /// @notice Sets the market's margin-ratios module. Governor only.
    /// @param newMarginRatios The successor margin-ratios module.
    function setMarginRatiosModule(IMarginRatios newMarginRatios) external;

    /// @notice Sets the market's price-impact module. Governor only.
    /// @param newPriceImpact The successor price-impact module.
    function setPriceImpactModule(IPriceImpact newPriceImpact) external;

    /// @notice Rotates the market's withdrawal controller. New payouts route through the new controller;
    /// the old one keeps custody of its pending claims, which stay releasable there under its own guardian
    /// and governor, so no claim migration is required.
    /// @param newController The successor controller; the zero address disables payout routing.
    function setWithdrawalController(address newController) external;

    /// @notice Sets the market's TVL hard cap. Raises only happen through the governor; the owner lowers
    /// immediately via lowerTvlCap.
    /// @param newTvlCap The new cap.
    function setTvlCap(uint256 newTvlCap) external;

    /// @notice Hands this market's delayed authority to a successor governor.
    /// @param newGovernor The successor governor; may not be the zero address.
    function setGovernor(address newGovernor) external;
}
