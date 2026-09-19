// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Structs.sol";

/*//////////////////////////////////////////////////////////////////////////
                                   MAKER
//////////////////////////////////////////////////////////////////////////*/

// `owner` is the recorded position owner (positionOwner[posId]); on liquidation `marginDelta`/`liquidityDelta` are 0
// since the liquidatee made no margin/liquidity request -- the forced amounts are in MakerLiquidated.
event MakerOpened(uint256 posId, address indexed owner);
event MakerAdjusted(
    uint256 posId,
    address indexed owner,
    int128 marginDelta,
    int128 liquidityDelta,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);
event MakerConverted(
    uint256 posId,
    address indexed owner,
    int128 marginDelta,
    int128 liquidityDelta,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);
event MakerClosed(
    uint256 posId,
    address indexed owner,
    int128 marginDelta,
    int128 liquidityDelta,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);
event MakerLiquidated(uint256 indexed posId, uint128 liquidityAmount, uint256 liqFee);
event MakerBackstopped(
    uint256 posId,
    uint128 marginIn,
    address posRecipient,
    int256 funding,
    uint256 longUtilFees,
    uint256 shortUtilFees,
    uint256 lpFees
);

/*//////////////////////////////////////////////////////////////////////////
                                   TAKER
//////////////////////////////////////////////////////////////////////////*/

// `owner` is the recorded position owner (positionOwner[posId]); on liquidation `marginDelta` is 0 since the
// liquidatee made no margin request -- the forced perp amount is in TakerLiquidated.
event TakerOpened(uint256 posId, address indexed owner, uint128 margin, SwapResult sr);
event TakerAdjusted(
    uint256 posId, address indexed owner, int128 marginDelta, SwapResult sr, int256 funding, uint256 utilFees
);
event TakerClosed(
    uint256 posId, address indexed owner, int128 marginDelta, SwapResult sr, int256 funding, uint256 utilFees
);
event TakerLiquidated(uint256 indexed posId, uint128 perpAmount, uint256 liqFee);
event TakerBackstopped(uint256 posId, uint128 marginIn, address posRecipient, int256 funding, uint256 utilFees);

/*//////////////////////////////////////////////////////////////////////////
                             POSITION OWNERSHIP
//////////////////////////////////////////////////////////////////////////*/

// Canonical ownership-indexing event, emitted on every ownership transition: open (zero -> holder),
// full close and full liquidation (owner -> zero), and backstop reassignment (owner -> recipient).
event PositionOwnerUpdated(uint256 indexed posId, address indexed oldOwner, address indexed newOwner);

/*//////////////////////////////////////////////////////////////////////////
                                   OTHER
//////////////////////////////////////////////////////////////////////////*/

event TickDeleted(int24 tick);
event CapacityUpdated(Capacity cap);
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
event UtilizationReserveRemovedFromMargin(uint256 amount, uint128 totalMargin);
event PhysicalCapacityUpdated(PhysicalCapacity physicalCap);
event SetGovernor(address indexed governor);
event SetWithdrawalController(address indexed controller);
event Abdicate(bytes4 indexed selector);
event SetBeacon(address indexed beacon);
event BeaconRecoveryUsed(address indexed oldBeacon, address indexed newBeacon);
event SetFeesModule(address indexed fees);
event OpenInterestUpdated(OpenInterest oi);
event CumulativesAccrued(Cumulatives cumls);
event ProtocolFeeSynced(uint256 protocolFee);
event SetFundingModule(address indexed funding);
event SetPricingModule(address indexed pricing);
event SetEmaWindow(uint24 emaWindow);
event SetLatency(uint32 latency);
event SetPriceImpactModule(address indexed priceImpact);
event PermissionlessDonationsEnabledSet(bool enabled);
event RatesAndEmasRefreshed(Rates rates, PricePair emas);
event SetMarginRatiosModule(address indexed marginRatios);
event CreatorFeesCollected(uint256 amount, address recipient);
event ProtocolFeesCollected(uint256 amount, address recipient);
event MarginTransferred(int128 marginDelta, uint128 totalMargin);
/// @dev Emitted when taker swap fees are reclassified out of the margin pool. Together with
/// MarginTransferred, the last totalMargin-bearing event in a transaction is the final total.
event SwapFeesRemovedFromMargin(uint256 feeAmount, uint128 totalMargin);
event TicksCrossed(int24 startingTick, int24 endingTick, bool zeroForOne);
event Donated(address donor, uint128 amount, uint128 badDebt, uint80 insurance);
event BadDebtAccounted(uint256 badDebt, uint256 insuranceConsumed, uint256 insuranceAfter, uint128 badDebtAfter);
event LossSocialized(uint256 originalAmount, uint256 feeCharged, uint128 badDebtAfter);
event TickInitialized(int24 tick, int256 cumlFundingOppX96, int256 cumlFundingDivSqrtPOppX192);

/*//////////////////////////////////////////////////////////////////////////
                           WITHDRAWAL CONTROLLER
//////////////////////////////////////////////////////////////////////////*/

event ReleasesPaused();
event ReleasesUnpaused();
event ClaimPaused(uint256 indexed claimId);
event ClaimUnpaused(uint256 indexed claimId);
event ChallengeWindowSet(uint48 challengeWindow);
event RateLimitSet(uint128 capacity, uint128 refillPerSecond);
event InstantPayout(address indexed recipient, uint128 amount, uint128 availableAfter);
event ClaimCreated(uint256 indexed claimId, address indexed recipient, uint128 amount);
event ClaimReleased(uint256 indexed claimId, address indexed recipient, uint128 amount);
event ClaimReduced(
    uint256 indexed claimId, uint128 oldAmount, uint128 newAmount, bytes32 evidenceHash, address guardian
);
event SetTvlCap(uint256 tvlCap);
event ControllerInitialized(address indexed perp, uint128 capacity, uint128 refillPerSecond, uint48 challengeWindow);
