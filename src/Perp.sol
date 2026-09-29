// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Errors} from "./libraries/Errors.sol";
import {MODIFY_LIQUIDITY, POOL_MANAGER, SWAP, TICK_SPACING} from "./libraries/Constants.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    Capacity,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    ModuleReads,
    Modules,
    MoveMakerParams,
    OpenInterest,
    OpenMakerParams,
    OpenTakerParams,
    PerpStorage,
    PhysicalCapacity,
    Position,
    PositionPreview,
    PricePair,
    Rates,
    Snapshot,
    SolvencyState,
    Taker,
    UtilizationBand
} from "./libraries/Structs.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
import {SafeBeaconIndex} from "./libraries/SafeBeaconIndex.sol";
import {PerpPreviewLogic} from "./libraries/PerpPreviewLogic.sol";
import {PerpLiquidationLogic} from "./libraries/PerpLiquidationLogic.sol";
import {PerpMakerMoveLogic} from "./libraries/PerpMakerMoveLogic.sol";
import {PerpAmmLogic} from "./libraries/PerpAmmLogic.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @dev OVERVIEW
/// This contract manages a single perp market. It owns the market's persistent state, exposes the user and admin entry
/// points, records position ownership, and implements the Uniswap V4 unlock callback used by PerpLogic. Most market
/// accounting and risk logic is delegated to PerpLogic, where the perp mechanics are documented in detail.
///
/// @dev UNISWAP V4 INTEGRATION
/// The market is backed by a dedicated Uniswap V4 pool. During maker, taker, liquidation, and settlement flows,
/// PerpLogic calls the Uniswap V4 PoolManager through unlock(). This contract receives the unlock callback, performs
/// the requested pool operation, and mints or burns PoolManager claim balances to settle accounting-token deltas.
/// Donations do not go through unlock(): donate() moves USDC directly into insurance/bad-debt accounting and never
/// touches the pool.
///
/// @dev MODULES
/// Market behavior is parameterized by a set of configurable modules that define core perp behavior. These modules are
/// trusted market configuration, and changes to them can materially affect market logic and position accounting. The
/// module system and its mechanics are explained in more detail in PerpLogic.
///
/// @dev TRUST ASSUMPTIONS
/// Modules are trusted market configuration. A malicious or misconfigured module can affect pricing, funding, fees,
/// margin requirements, liquidation eligibility, and whether trades are accepted.
///
/// @dev BEACON MIGRATION
/// setBeacon switches the index oracle. The new beacon is validated first. If the current beacon is readable,
/// funding and utilization accrue on old-beacon state and the index EMA carries that history, converging to
/// the new beacon over ~EMA window. If the current beacon cannot be read, funding and utilization still
/// accrue using the incoming index as the spot observation, and BeaconRecoveryUsed is emitted. The admin is
/// responsible (consistent with the module trust model) for only migrating between beacons with compatible
/// scales and price levels, and for avoiding migrations during stressed markets, since an index jump distorts
/// mark, funding, and health checks until the EMA converges.
///
/// @dev GOVERNED ADMIN
/// Module addresses are changed by the market's governor - an external timelock (OpenZeppelin
/// TimelockController for PerpCity markets), so scheduling, delay, and cancellation live there rather than
/// in this contract. A selector may also be abdicated, permanently and irreversibly disabling that function
/// for this market; that guarantee has no timelock equivalent, so it stays here. The EMA window and the
/// beacon-staleness latency are instead owner-set (setEmaWindow / setLatency), immediate and untimelocked.
///
/// @dev FEES
/// Creator and protocol fees accrue in this contract. Creator fees are governed by the fee module. The protocol fee is
/// cached from the ProtocolFeeManager and can be refreshed with syncProtocolFee().
///
/// @dev DONATIONS
/// donate() permanently contributes USDC to the market: bad debt is repaid first and any excess is credited to
/// insurance. Donations are restricted to the market owner unless the owner enables permissionless donations.
///
/// @dev POSITION OWNERSHIP
/// Positions are plain protocol records, not ERC-721 tokens. Each active position has exactly one owner recorded in
/// the packed Position.owner field (exposed via positionOwner); the zero address means no active position exists for
/// that ID, and IDs are monotonically increasing
/// and never reused. Only the exact recorded owner may adjust a position; there are no transfers, approvals, or
/// operators. Ownership is set at open, cleared on full close or full liquidation, and reassigned only by a
/// successful backstop. The recorded owner is also the payout authority: withdrawals and liquidation proceeds are
/// paid to the owner loaded for that operation. Owners may be contracts; the core performs no receiver-interface
/// calls. On the instant payout path, liquidation may fail if the position owner cannot receive USDC (a queued
/// payout escrows in the controller instead); backstopping is intended to remain
/// available for these positions once they fall below the backstop threshold.

/// @dev WITHDRAWAL ROUTING AND GOVERNOR
/// Every external USDC payout routes through the market's withdrawal controller (PerpLogic.releasePayout);
/// the zero address disables routing. The governor - a per-market delayed authority supplied by the market
/// creator - can rotate the controller and loosen its protections; the market owner (the controller's
/// guardian) can only restrict. See WithdrawalController for the full trust model.
contract Perp is IPerp, IUnlockCallback, Ownable {
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    PoolId public immutable POOL_ID;
    Currency public immutable CURRENCY_0;
    Currency public immutable CURRENCY_1;
    IHooks public immutable HOOKS;

    /// @dev Storage for the Perp market.
    PerpStorage internal _s;

    /// @dev Governed functions permanently disabled for this market; see abdicate().
    mapping(bytes4 => bool) public abdicated;

    /*//////////////////////////////////////////////////////////////////////////
                                     MODIFIERS
    //////////////////////////////////////////////////////////////////////////*/

    modifier onlyGovernor() {
        require(msg.sender == _s.governor, Errors.NotGovernor());
        _;
    }

    /// @dev Abdication is permanent and per-selector: it is the one guarantee an external timelock cannot
    /// express, since revoking a proposer role is global and reversible. Kept so a market can irreversibly
    /// renounce a configuration power.
    modifier notAbdicated() {
        require(!abdicated[msg.sig], Errors.Abdicated());
        _;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    constructor(
        IProtocolFeeManager protocolFeeManager,
        uint256 _protocolFee,
        address _owner,
        address _governor,
        address _withdrawalController,
        Modules memory _modules,
        PoolKey memory _poolKey,
        uint24 _emaWindow,
        uint32 _latency,
        uint128 index
    ) {
        require(_governor != address(0), Errors.ZeroAddress());

        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        HOOKS = _poolKey.hooks;
        POOL_ID = _poolKey.toId();
        PROTOCOL_FEE_MANAGER = protocolFeeManager;

        _s.emas = PricePair({ammPrice: index, index: index});
        _s.emaWindow = _emaWindow;
        _s.governor = _governor;
        _s.latency = _latency;
        _s.modules = _modules;
        _s.nextPosId = 1;
        _s.protocolFee = SafeCastLib.toUint24(_protocolFee);
        _s.rates.lastMark = _modules.pricing.fairPrice(index, index, index, index);
        _s.rates.lastTouch = uint40(block.timestamp);
        _s.tvlCap = type(uint256).max;
        _s.withdrawalController = _withdrawalController;

        _initializeOwner(_owner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 MARKET STATE VIEW
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerp
    function accountedTvl() external view returns (uint256 tvl) {
        FeeFund memory fees = _s.feeFund;
        tvl = uint256(_s.solvencyState.totalMargin) + uint256(fees.insurance) + uint256(fees.creatorFees)
            + uint256(fees.protocolFees);
    }

    /// @inheritdoc IPerp
    function capacity() external view returns (Capacity memory) {
        return _s.cap;
    }

    /// @inheritdoc IPerp
    function cumulatives() external view returns (Cumulatives memory) {
        return _s.cumls;
    }

    /// @inheritdoc IPerp
    function emaWindow() external view returns (uint24) {
        return _s.emaWindow;
    }

    /// @inheritdoc IPerp
    function feeFund() external view returns (FeeFund memory) {
        return _s.feeFund;
    }

    /// @inheritdoc IPerp
    function fundingState() external view returns (FundingState memory) {
        return _s.fundingState;
    }

    /// @inheritdoc IPerp
    function governor() external view returns (address) {
        return _s.governor;
    }

    /// @inheritdoc IPerp
    function latency() external view returns (uint32) {
        return _s.latency;
    }

    /// @inheritdoc IPerp
    function makerDetails(uint256 posId) external view returns (Maker memory) {
        return _s.makers[posId];
    }

    /// @inheritdoc IPerp
    function modules() external view returns (Modules memory) {
        return _s.modules;
    }

    /// @inheritdoc IPerp
    function nextPosId() external view returns (uint256) {
        return _s.nextPosId;
    }

    /// @inheritdoc IPerp
    function openInterest() external view returns (OpenInterest memory) {
        return _s.oi;
    }

    /// @inheritdoc IPerp
    function owner() public view override(IPerp, Ownable) returns (address) {
        return super.owner();
    }

    /// @inheritdoc IPerp
    function permissionlessDonationsEnabled() external view returns (bool) {
        return _s.permissionlessDonationsEnabled;
    }

    /// @inheritdoc IPerp
    function physicalCloseCapacity() external view returns (uint128 longClose, uint128 shortClose) {
        PhysicalCapacity memory phys = _s.physicalCap;
        longClose = uint128(FixedPointMathLib.min(phys.longCloseX64 >> 64, type(uint128).max));
        shortClose = uint128(FixedPointMathLib.min(phys.shortCloseX64 >> 64, type(uint128).max));
    }

    /// @inheritdoc IPerp
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey({currency0: CURRENCY_0, currency1: CURRENCY_1, fee: 0, tickSpacing: TICK_SPACING, hooks: HOOKS});
    }

    /// @inheritdoc IPerp
    function poolState() external view returns (int24 tick, uint160 sqrtPrice, uint256 ammPrice, uint128 liquidity) {
        (tick, sqrtPrice, ammPrice) = PerpAmmLogic.poolState(POOL_ID);
        liquidity = StateLibrary.getLiquidity(POOL_MANAGER, POOL_ID);
    }

    /// @inheritdoc IPerp
    function positions(uint256 posId) external view returns (Position memory) {
        return _s.positions[posId];
    }

    /// @inheritdoc IPerp
    function positionOwner(uint256 posId) external view returns (address) {
        return _s.positions[posId].owner;
    }

    /// @inheritdoc IPerp
    function moduleReads() external view returns (ModuleReads memory) {
        return PerpPreviewLogic.moduleReads(_s, POOL_ID);
    }

    /// @inheritdoc IPerp
    function previewPosition(uint256 posId) external view returns (PositionPreview memory) {
        require(_positionExists(posId), Errors.PositionDoesNotExist());
        return PerpPreviewLogic.previewPosition(_s, POOL_ID, posId);
    }

    /// @inheritdoc IPerp
    function protocolFee() external view returns (uint256) {
        return _s.protocolFee;
    }

    /// @inheritdoc IPerp
    function rates() external view returns (Rates memory) {
        return _s.rates;
    }

    /// @inheritdoc IPerp
    function readBeaconIndex(IBeacon beacon) external view returns (uint128) {
        return SafeBeaconIndex.read(beacon, _s.latency);
    }

    /// @inheritdoc IPerp
    function solvencyState() external view returns (SolvencyState memory) {
        return _s.solvencyState;
    }

    /// @inheritdoc IPerp
    function takerDetails(uint256 posId) external view returns (Taker memory) {
        return _s.takers[posId];
    }

    /// @inheritdoc IPerp
    function tvlCap() external view returns (uint256) {
        return _s.tvlCap;
    }

    /// @inheritdoc IPerp
    function utilizationBand() external view returns (UtilizationBand memory) {
        return _s.utilizationBand;
    }

    /// @inheritdoc IPerp
    function withdrawalController() external view returns (address) {
        return _s.withdrawalController;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   MAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerp
    function openMaker(OpenMakerParams calldata params) external returns (uint256 posId) {
        _checkDeadline(params.deadline);
        _validateMarginInput(params.margin);
        require(params.holder != address(0), Errors.ZeroAddress());
        posId = PerpLogic.openMaker(_s, POOL_ID, params);
        _updatePositionOwner(posId, address(0), params.holder);
    }

    /// @inheritdoc IPerp
    function adjustMaker(AdjustMakerParams calldata params) external {
        _checkDeadline(params.deadline);
        address posOwner = _positionOwner(params.posId);
        require(msg.sender == posOwner, Errors.UnauthorizedCaller());
        require(_s.makers[params.posId].liquidity != 0, Errors.NonMakerPosition());
        bool closed = PerpLogic.adjustMaker(_s, POOL_ID, params, posOwner);
        if (closed) _updatePositionOwner(params.posId, posOwner, address(0));
    }

    /// @inheritdoc IPerp
    function moveMaker(MoveMakerParams calldata params) external {
        _checkDeadline(params.deadline);
        address posOwner = _positionOwner(params.posId);
        require(msg.sender == posOwner, Errors.UnauthorizedCaller());
        require(_s.makers[params.posId].liquidity != 0, Errors.NonMakerPosition());
        PerpMakerMoveLogic.moveMaker(_s, POOL_ID, params, posOwner);
    }

    /// @inheritdoc IPerp
    function liquidateMaker(uint256 posId, address liquidationFeeRecipient, uint128 liquidityAmount) external {
        // May revert if a full liquidation closes the position and the owner cannot receive USDC.
        address posOwner = _positionOwner(posId);
        require(_s.makers[posId].liquidity != 0, Errors.NonMakerPosition());
        bool closed =
            PerpLiquidationLogic.liquidateMaker(_s, POOL_ID, posId, posOwner, liquidationFeeRecipient, liquidityAmount);
        if (closed) _updatePositionOwner(posId, posOwner, address(0));
    }

    /// @inheritdoc IPerp
    /// @dev marginIn is capped at type(int128).max because collateral transfers and margin-delta events are signed.
    /// Backstopping is the only operation that may reassign an active position without the current owner's
    /// authorization; ownership is reassigned only after the backstop accounting succeeds, and is left untouched
    /// when the recipient is already the owner.
    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient, uint64 deadline) external {
        _checkDeadline(deadline);
        _validateMarginInput(marginIn);
        address posOwner = _positionOwner(posId);
        require(positionRecipient != address(0), Errors.ZeroAddress());
        require(_s.makers[posId].liquidity != 0, Errors.NonMakerPosition());
        PerpLiquidationLogic.backstopMaker(_s, POOL_ID, posId, marginIn, positionRecipient);
        if (positionRecipient != posOwner) _updatePositionOwner(posId, posOwner, positionRecipient);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   TAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerp
    function openTaker(OpenTakerParams calldata params) external returns (uint256 posId) {
        _checkDeadline(params.deadline);
        _validateMarginInput(params.margin);
        require(params.holder != address(0), Errors.ZeroAddress());
        posId = PerpLogic.openTaker(_s, POOL_ID, params);
        _updatePositionOwner(posId, address(0), params.holder);
    }

    /// @inheritdoc IPerp
    function adjustTaker(AdjustTakerParams calldata params) external {
        _checkDeadline(params.deadline);
        address posOwner = _positionOwner(params.posId);
        require(msg.sender == posOwner, Errors.UnauthorizedCaller());
        require(_s.makers[params.posId].liquidity == 0, Errors.NonTakerPosition());
        if (params.reduceOnly) _checkReduceOnly(_s.positions[params.posId].delta.amount0(), params.perpDelta);
        bool closed = PerpLogic.adjustTaker(_s, POOL_ID, params, posOwner);
        if (closed) _updatePositionOwner(params.posId, posOwner, address(0));
    }

    /// @inheritdoc IPerp
    function liquidateTaker(uint256 posId, address liquidationFeeRecipient, uint128 perpAmount) external {
        // May revert if a full liquidation closes the position and the owner cannot receive USDC.
        address posOwner = _positionOwner(posId);
        require(_s.makers[posId].liquidity == 0, Errors.NonTakerPosition());
        bool closed =
            PerpLiquidationLogic.liquidateTaker(_s, POOL_ID, posId, posOwner, liquidationFeeRecipient, perpAmount);
        if (closed) _updatePositionOwner(posId, posOwner, address(0));
    }

    /// @inheritdoc IPerp
    /// @dev marginIn is capped at type(int128).max because collateral transfers and margin-delta events are signed.
    /// Backstopping is the only operation that may reassign an active position without the current owner's
    /// authorization; ownership is reassigned only after the backstop accounting succeeds, and is left untouched
    /// when the recipient is already the owner.
    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient, uint64 deadline) external {
        _checkDeadline(deadline);
        _validateMarginInput(marginIn);
        address posOwner = _positionOwner(posId);
        require(positionRecipient != address(0), Errors.ZeroAddress());
        require(_s.makers[posId].liquidity == 0, Errors.NonTakerPosition());
        PerpLiquidationLogic.backstopTaker(_s, POOL_ID, posId, marginIn, positionRecipient);
        if (positionRecipient != posOwner) _updatePositionOwner(posId, posOwner, positionRecipient);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   PERMISSIONLESS
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerp
    function touch() external {
        PerpLogic.touch(_s, POOL_ID);
    }

    /// @inheritdoc IPerp
    function donate(uint128 amount) external {
        require(_s.permissionlessDonationsEnabled || msg.sender == owner(), Errors.DonationsRestricted());
        require(amount != 0, Errors.ZeroAmount());
        PerpLogic.donate(_s, amount);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   PROTOCOL FEES
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerp
    function collectProtocolFees(address recipient) external {
        require(PROTOCOL_FEE_MANAGER.canCollectProtocolFees(msg.sender), Errors.UnauthorizedCaller());
        uint80 protocolFees = _s.feeFund.protocolFees;
        _s.feeFund.protocolFees = 0;
        PerpLogic.releasePayout(_s.withdrawalController, recipient, protocolFees);
        emit ProtocolFeesCollected(protocolFees, recipient);
    }

    /// @inheritdoc IPerp
    function syncProtocolFee() external {
        _s.protocolFee = SafeCastLib.toUint24(PROTOCOL_FEE_MANAGER.protocolFee());
        emit ProtocolFeeSynced(_s.protocolFee);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerp
    function collectCreatorFees(address recipient) external onlyOwner {
        uint80 creatorFees = _s.feeFund.creatorFees;
        _s.feeFund.creatorFees = 0;
        PerpLogic.releasePayout(_s.withdrawalController, recipient, creatorFees);
        emit CreatorFeesCollected(creatorFees, recipient);
    }

    /// @inheritdoc IPerp
    function lowerTvlCap(uint256 newTvlCap) external onlyOwner {
        require(newTvlCap < _s.tvlCap, Errors.AmountNotDecreased());
        _s.tvlCap = newTvlCap;
        emit SetTvlCap(newTvlCap);
    }

    /// @inheritdoc IPerp
    function setEmaWindow(uint24 newEmaWindow) external onlyOwner {
        require(newEmaWindow != 0, Errors.EmaWindowTooLow());
        Snapshot memory snap = PerpLogic.accrue(_s, POOL_ID);
        _s.emaWindow = newEmaWindow;
        PerpLogic.refreshRatesAndEmas(_s, POOL_ID, snap.spots, snap.emas, snap.markPrice, false);
        emit SetEmaWindow(newEmaWindow);
    }

    /// @inheritdoc IPerp
    /// @dev Deliberately does not accrue: accrual reads the beacon, and that read reverts while the current
    /// observation is stale - raising latency must remain callable exactly then. Lazy accrual never subdivides
    /// idle intervals, so the skipped settlement is consistent with every other idle period.
    function setLatency(uint32 newLatency) external onlyOwner {
        _s.latency = newLatency;
        emit SetLatency(newLatency);
    }

    /// @inheritdoc IPerp
    function setPermissionlessDonationsEnabled(bool enabled) external onlyOwner {
        _s.permissionlessDonationsEnabled = enabled;
        emit PermissionlessDonationsEnabledSet(enabled);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      GOVERNOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerp
    function abdicate(bytes4 selector) external onlyGovernor notAbdicated {
        abdicated[selector] = true;
        emit Abdicate(selector);
    }

    /// @inheritdoc IPerp
    /// @dev Accrual runs against the current beacon first when it can be read, so funding and
    /// utilization up to the switch settle on old-beacon state. The outgoing beacon is
    /// read once and passed into accrue. If that read fails, accrue uses the incoming
    /// index.
    function setBeacon(IBeacon newBeacon) external onlyGovernor notAbdicated {
        require(address(newBeacon) != address(0), Errors.ZeroAddress());

        uint128 incomingIndex = SafeBeaconIndex.read(newBeacon, _s.latency);
        IBeacon outgoingBeacon = _s.modules.beacon;

        // Use low level call to read index.
        (bool ok, bytes memory data) = address(this).staticcall(abi.encodeCall(this.readBeaconIndex, (outgoingBeacon)));

        // If the low level call succeeds, use the returned index. Otherwise, use the incoming index.
        uint128 indexToUse = ok ? abi.decode(data, (uint128)) : incomingIndex;
        if (!ok) emit BeaconRecoveryUsed(address(outgoingBeacon), address(newBeacon));

        Snapshot memory snap = PerpLogic.accrue(_s, POOL_ID, indexToUse);

        _s.modules.beacon = newBeacon;
        snap.spots.index = incomingIndex;
        PerpLogic.refreshRatesAndEmas(_s, POOL_ID, snap.spots, snap.emas, false);
        emit SetBeacon(address(newBeacon));
    }

    /// @inheritdoc IPerp
    function setFeesModule(IFees newFees) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(_s, POOL_ID);
        _s.modules.fees = newFees;
        PerpLogic.refreshRatesAndEmas(_s, POOL_ID, snap.spots, snap.emas, snap.markPrice, false);
        emit SetFeesModule(address(newFees));
    }

    /// @inheritdoc IPerp
    function setFundingModule(IFunding newFunding) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(_s, POOL_ID);
        _s.modules.funding = newFunding;
        PerpLogic.refreshRatesAndEmas(_s, POOL_ID, snap.spots, snap.emas, snap.markPrice, false);
        emit SetFundingModule(address(newFunding));
    }

    /// @inheritdoc IPerp
    function setGovernor(address newGovernor) external onlyGovernor notAbdicated {
        require(newGovernor != address(0), Errors.ZeroAddress());
        _s.governor = newGovernor;
        emit SetGovernor(newGovernor);
    }

    /// @inheritdoc IPerp
    function setMarginRatiosModule(IMarginRatios newMarginRatios) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(_s, POOL_ID);
        _s.modules.marginRatios = newMarginRatios;
        PerpLogic.refreshRatesAndEmas(_s, POOL_ID, snap.spots, snap.emas, snap.markPrice, false);
        emit SetMarginRatiosModule(address(newMarginRatios));
    }

    /// @inheritdoc IPerp
    function setPriceImpactModule(IPriceImpact newPriceImpact) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(_s, POOL_ID);
        _s.modules.priceImpact = newPriceImpact;
        PerpLogic.refreshRatesAndEmas(_s, POOL_ID, snap.spots, snap.emas, snap.markPrice, false);
        emit SetPriceImpactModule(address(newPriceImpact));
    }

    /// @inheritdoc IPerp
    function setPricingModule(IPricing newPricing) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(_s, POOL_ID);
        _s.modules.pricing = newPricing;
        PerpLogic.refreshRatesAndEmas(_s, POOL_ID, snap.spots, snap.emas, false);
        emit SetPricingModule(address(newPricing));
    }

    /// @inheritdoc IPerp
    function setTvlCap(uint256 newTvlCap) external onlyGovernor notAbdicated {
        _s.tvlCap = newTvlCap;
        emit SetTvlCap(newTvlCap);
    }

    /// @inheritdoc IPerp
    function setWithdrawalController(address newController) external onlyGovernor notAbdicated {
        _s.withdrawalController = newController;
        emit SetWithdrawalController(newController);
    }

    /*//////////////////////////////////////////////////////////////////////////
                             UNISWAP V4 UNLOCK CALLBACK
    //////////////////////////////////////////////////////////////////////////*/

    function unlockCallback(bytes calldata data) external override returns (bytes memory encodedDelta) {
        require(msg.sender == address(POOL_MANAGER), Errors.NotPoolManager());

        (uint8 action, bytes memory encodedParams) = abi.decode(data, (uint8, bytes));

        Delta balanceDelta;
        Delta feeDelta;

        if (action == MODIFY_LIQUIDITY) {
            (balanceDelta, feeDelta) =
                POOL_MANAGER.modifyLiquidity(poolKey(), abi.decode(encodedParams, (LiqParams)), "");
        } else if (action == SWAP) {
            balanceDelta = POOL_MANAGER.swap(poolKey(), abi.decode(encodedParams, (SwapParams)), "");
        } else {
            revert Errors.InvalidCallbackAction();
        }

        int256 currency0Delta = balanceDelta.amount0();
        int256 currency1Delta = balanceDelta.amount1();

        if (currency0Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_0.toId(), uint256(currency0Delta));
        else if (currency0Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_0.toId(), uint256(-currency0Delta));

        if (currency1Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_1.toId(), uint256(currency1Delta));
        else if (currency1Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_1.toId(), uint256(-currency1Delta));

        return action == MODIFY_LIQUIDITY ? abi.encode(balanceDelta, feeDelta) : abi.encode(balanceDelta);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 POSITION OWNERSHIP
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The ownership field on Position is the canonical active-position existence check. Existence is never
    /// inferred from maker liquidity, taker exposure, margin, or other economic fields: valid positions can
    /// temporarily hold zero-valued fields, and conversion changes which detail structure is populated.
    function _positionExists(uint256 posId) private view returns (bool) {
        return _s.positions[posId].owner != address(0);
    }

    /// @dev Loads a position's recorded owner, reverting for nonexistent positions so every entry point
    /// reports PositionDoesNotExist consistently before any authorization or position-type check.
    function _positionOwner(uint256 posId) private view returns (address posOwner) {
        posOwner = _s.positions[posId].owner;
        require(posOwner != address(0), Errors.PositionDoesNotExist());
    }

    /// @dev Single write path for every ownership transition (open, full close, full liquidation, backstop
    /// reassignment) so each one emits the canonical ownership-indexing event.
    function _updatePositionOwner(uint256 posId, address oldOwner, address newOwner) private {
        _s.positions[posId].owner = newOwner;
        emit PositionOwnerUpdated(posId, oldOwner, newOwner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  INTERNAL CHECKS
    //////////////////////////////////////////////////////////////////////////*/

    function _checkDeadline(uint64 deadline) private view {
        require(block.timestamp <= deadline, Errors.DeadlineExpired());
    }

    /// @dev Checks if delta reduces the perp position.
    function _checkReduceOnly(int128 positionPreDelta, int256 delta) private pure {
        int256 positionPostDelta = int256(positionPreDelta) + delta;

        // Revert if delta increases the perp position.
        require(
            FixedPointMathLib.abs(positionPostDelta) <= FixedPointMathLib.abs(int256(positionPreDelta)),
            Errors.ReduceOnlyViolated()
        );

        // Revert if delta changes the sign of the perp position.
        require(
            positionPostDelta == 0 || (positionPostDelta > 0) == (positionPreDelta > 0), Errors.ReduceOnlyViolated()
        );
    }

    /// @dev Margin is packed as uint96 next to owner; reject anything above that width (also ≤ int128.max).
    function _validateMarginInput(uint128 margin) private pure {
        require(margin <= type(uint96).max, Errors.MarginTooHigh());
    }
}
