// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Events.sol";
import "./libraries/Constants.sol";
import "./libraries/Structs.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
import {SafeBeaconIndex} from "./libraries/SafeBeaconIndex.sol";
import {PerpPreviewLogic} from "./libraries/PerpPreviewLogic.sol";
import {PerpLiquidationLogic} from "./libraries/PerpLiquidationLogic.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {IWithdrawalController} from "./interfaces/IWithdrawalController.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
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
/// positionOwner; the zero address means no active position exists for that ID, and IDs are monotonically increasing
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

    /// @dev Canonical active-position ownership; the zero address means no active position exists for that ID.
    mapping(uint256 => address) public positionOwner;

    PerpStorage internal s;

    /// @dev Governed functions permanently disabled for this market; see abdicate().
    mapping(bytes4 => bool) public abdicated;

    /// @inheritdoc IPerp
    function owner() public view override(IPerp, Ownable) returns (address) {
        return super.owner();
    }

    modifier onlyGovernor() {
        if (msg.sender != s.governor) revert NotGovernor();
        _;
    }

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
        if (_governor == address(0)) revert ZeroAddress();

        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        HOOKS = _poolKey.hooks;
        POOL_ID = _poolKey.toId();
        PROTOCOL_FEE_MANAGER = protocolFeeManager;

        s.emas = PricePair({ammPrice: index, index: index});
        s.emaWindow = _emaWindow;
        s.governor = _governor;
        s.latency = _latency;
        s.modules = _modules;
        s.nextPosId = 1;
        s.protocolFee = _protocolFee;
        s.rates.lastMark = _modules.pricing.fairPrice(index, index, index, index);
        s.rates.lastTouch = uint40(block.timestamp);
        s.tvlCap = type(uint256).max;
        s.withdrawalController = _withdrawalController;

        _initializeOwner(_owner);
    }

    /// @inheritdoc IPerp
    function withdrawalController() external view returns (address) {
        return s.withdrawalController;
    }

    /// @inheritdoc IPerp
    function governor() external view returns (address) {
        return s.governor;
    }

    /// @inheritdoc IPerp
    function nextPosId() external view returns (uint256) {
        return s.nextPosId;
    }

    /// @inheritdoc IPerp
    function protocolFee() external view returns (uint256) {
        return s.protocolFee;
    }

    /// @inheritdoc IPerp
    function permissionlessDonationsEnabled() external view returns (bool) {
        return s.permissionlessDonationsEnabled;
    }

    /// @inheritdoc IPerp
    function emaWindow() external view returns (uint24) {
        return s.emaWindow;
    }

    /// @inheritdoc IPerp
    function latency() external view returns (uint32) {
        return s.latency;
    }

    /// @inheritdoc IPerp
    function modules() external view returns (Modules memory) {
        return s.modules;
    }

    /* POOL STATE VIEW */

    /// @inheritdoc IPerp
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, HOOKS);
    }

    /// @inheritdoc IPerp
    function positions(uint256 posId) external view returns (Position memory) {
        return s.positions[posId];
    }

    /// @inheritdoc IPerp
    function makerDetails(uint256 posId) external view returns (Maker memory) {
        return s.makers[posId];
    }

    /// @inheritdoc IPerp
    function takerDetails(uint256 posId) external view returns (Taker memory) {
        return s.takers[posId];
    }

    /// @inheritdoc IPerp
    function previewPosition(uint256 posId) external view returns (PositionPreview memory) {
        if (!_positionExists(posId)) revert PositionDoesNotExist();
        return PerpPreviewLogic.previewPosition(s, POOL_ID, posId);
    }

    /// @inheritdoc IPerp
    function feeFund() external view returns (FeeFund memory) {
        return s.feeFund;
    }

    /// @inheritdoc IPerp
    function solvencyState() external view returns (SolvencyState memory) {
        return s.solvencyState;
    }

    /// @inheritdoc IPerp
    function fundingState() external view returns (FundingState memory) {
        return s.fundingState;
    }

    /// @inheritdoc IPerp
    function openInterest() external view returns (OpenInterest memory) {
        return s.oi;
    }

    /// @inheritdoc IPerp
    function capacity() external view returns (Capacity memory) {
        return s.cap;
    }

    /// @inheritdoc IPerp
    function utilizationBand() external view returns (UtilizationBand memory) {
        return s.utilizationBand;
    }

    /// @inheritdoc IPerp
    function physicalCloseCapacity() external view returns (uint128 longClose, uint128 shortClose) {
        PhysicalCapacity memory phys = s.physicalCap;
        longClose = uint128(FixedPointMathLib.min(phys.longCloseX64 >> 64, type(uint128).max));
        shortClose = uint128(FixedPointMathLib.min(phys.shortCloseX64 >> 64, type(uint128).max));
    }

    /// @inheritdoc IPerp
    function accountedTvl() external view returns (uint256 tvl) {
        FeeFund memory fees = s.feeFund;
        tvl = uint256(s.solvencyState.totalMargin) + uint256(fees.insurance) + uint256(fees.creatorFees)
            + uint256(fees.protocolFees);
    }

    /// @inheritdoc IPerp
    function tvlCap() external view returns (uint256) {
        return s.tvlCap;
    }

    /// @inheritdoc IPerp
    function rates() external view returns (Rates memory) {
        return s.rates;
    }

    /// @inheritdoc IPerp
    function cumulatives() external view returns (Cumulatives memory) {
        return s.cumls;
    }

    /// @inheritdoc IPerp
    function poolState() external view returns (int24 tick, uint160 sqrtPrice, uint256 ammPrice, uint128 liquidity) {
        (sqrtPrice, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        ammPrice = FixedPointMathLib.fullMulDivN(sqrtPrice, sqrtPrice, Q96_RES);
        liquidity = StateLibrary.getLiquidity(POOL_MANAGER, POOL_ID);
    }

    /// @inheritdoc IPerp
    function readBeaconIndex(IBeacon beacon) external view returns (uint128) {
        return SafeBeaconIndex.read(beacon, s.latency);
    }

    /* POSITION OWNERSHIP */

    /// @dev The ownership mapping is the canonical active-position existence check. Existence is never inferred
    /// from maker liquidity, taker exposure, margin, or other economic fields: valid positions can temporarily
    /// hold zero-valued fields, and conversion changes which detail structure is populated.
    function _positionExists(uint256 posId) internal view returns (bool) {
        return positionOwner[posId] != address(0);
    }

    /// @dev Loads a position's recorded owner, reverting for nonexistent positions so every entry point
    /// reports PositionDoesNotExist consistently before any authorization or position-type check.
    function _positionOwner(uint256 posId) internal view returns (address posOwner) {
        posOwner = positionOwner[posId];
        if (posOwner == address(0)) revert PositionDoesNotExist();
    }

    /// @dev Single write path for every ownership transition (open, full close, full liquidation, backstop
    /// reassignment) so each one emits the canonical ownership-indexing event.
    function _updatePositionOwner(uint256 posId, address oldOwner, address newOwner) internal {
        positionOwner[posId] = newOwner;
        emit PositionOwnerUpdated(posId, oldOwner, newOwner);
    }

    /* GOVERNED FUNCTIONALITY */

    /// @dev Abdication is permanent and per-selector: it is the one guarantee an external timelock cannot
    /// express, since revoking a proposer role is global and reversible. Kept so a market can irreversibly
    /// renounce a configuration power.
    modifier notAbdicated() {
        if (abdicated[msg.sig]) revert Abdicated();
        _;
    }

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
        if (address(newBeacon) == address(0)) revert ZeroAddress();

        uint128 incomingIndex = SafeBeaconIndex.read(newBeacon, s.latency);
        IBeacon outgoingBeacon = s.modules.beacon;

        // Use low level call to read index.
        (bool ok, bytes memory data) = address(this).staticcall(abi.encodeCall(this.readBeaconIndex, (outgoingBeacon)));

        // If the low level call succeeds, use the returned index. Otherwise, use the incoming index.
        uint128 indexToUse = ok ? abi.decode(data, (uint128)) : incomingIndex;
        if (!ok) emit BeaconRecoveryUsed(address(outgoingBeacon), address(newBeacon));

        Snapshot memory snap = PerpLogic.accrue(s, POOL_ID, indexToUse);

        s.modules.beacon = newBeacon;
        snap.spots.index = incomingIndex;
        PerpLogic.refreshRatesAndEmas(s, POOL_ID, snap.spots, snap.emas);
        emit SetBeacon(address(newBeacon));
    }

    /// @inheritdoc IPerp
    function setPricingModule(IPricing newPricing) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(s, POOL_ID);
        s.modules.pricing = newPricing;
        PerpLogic.refreshRatesAndEmas(s, POOL_ID, snap.spots, snap.emas);
        emit SetPricingModule(address(newPricing));
    }

    /// @inheritdoc IPerp
    function setFundingModule(IFunding newFunding) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(s, POOL_ID);
        s.modules.funding = newFunding;
        PerpLogic.refreshRatesAndEmas(s, POOL_ID, snap.spots, snap.emas);
        emit SetFundingModule(address(newFunding));
    }

    /// @inheritdoc IPerp
    function setFeesModule(IFees newFees) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(s, POOL_ID);
        s.modules.fees = newFees;
        PerpLogic.refreshRatesAndEmas(s, POOL_ID, snap.spots, snap.emas);
        emit SetFeesModule(address(newFees));
    }

    /// @inheritdoc IPerp
    function setMarginRatiosModule(IMarginRatios newMarginRatios) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(s, POOL_ID);
        s.modules.marginRatios = newMarginRatios;
        PerpLogic.refreshRatesAndEmas(s, POOL_ID, snap.spots, snap.emas);
        emit SetMarginRatiosModule(address(newMarginRatios));
    }

    /// @inheritdoc IPerp
    function setPriceImpactModule(IPriceImpact newPriceImpact) external onlyGovernor notAbdicated {
        Snapshot memory snap = PerpLogic.accrue(s, POOL_ID);
        s.modules.priceImpact = newPriceImpact;
        PerpLogic.refreshRatesAndEmas(s, POOL_ID, snap.spots, snap.emas);
        emit SetPriceImpactModule(address(newPriceImpact));
    }

    /* FEES */

    /// @inheritdoc IPerp
    function collectCreatorFees(address recipient) external onlyOwner {
        uint80 creatorFees = s.feeFund.creatorFees;
        s.feeFund.creatorFees = 0;
        PerpLogic.releasePayout(s.withdrawalController, recipient, creatorFees);
        emit CreatorFeesCollected(creatorFees, recipient);
    }

    /// @inheritdoc IPerp
    function collectProtocolFees(address recipient) external {
        if (!PROTOCOL_FEE_MANAGER.canCollectProtocolFees(msg.sender)) revert UnauthorizedCaller();
        uint80 protocolFees = s.feeFund.protocolFees;
        s.feeFund.protocolFees = 0;
        PerpLogic.releasePayout(s.withdrawalController, recipient, protocolFees);
        emit ProtocolFeesCollected(protocolFees, recipient);
    }

    /// @inheritdoc IPerp
    function syncProtocolFee() external {
        s.protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();
        emit ProtocolFeeSynced(s.protocolFee);
    }

    /* MARKET ENTRY POINTS */

    /// @inheritdoc IPerp
    function openMaker(OpenMakerParams calldata params) external returns (uint256 posId) {
        _checkDeadline(params.deadline);
        _validateMarginInput(params.margin);
        if (params.holder == address(0)) revert ZeroAddress();
        posId = PerpLogic.openMaker(s, POOL_ID, params);
        _updatePositionOwner(posId, address(0), params.holder);
    }

    /// @inheritdoc IPerp
    function adjustMaker(AdjustMakerParams calldata params) external {
        _checkDeadline(params.deadline);
        address posOwner = _positionOwner(params.posId);
        if (msg.sender != posOwner) revert UnauthorizedCaller();
        if (s.makers[params.posId].liquidity == 0) revert NonMakerPosition();
        bool closed = PerpLogic.adjustMaker(s, POOL_ID, params, posOwner);
        if (closed) _updatePositionOwner(params.posId, posOwner, address(0));
    }

    /// @inheritdoc IPerp
    function liquidateMaker(uint256 posId, address liquidationFeeRecipient, uint128 liquidityAmount) external {
        // May revert if a full liquidation closes the position and the owner cannot receive USDC.
        address posOwner = _positionOwner(posId);
        if (s.makers[posId].liquidity == 0) revert NonMakerPosition();
        bool closed =
            PerpLiquidationLogic.liquidateMaker(s, POOL_ID, posId, posOwner, liquidationFeeRecipient, liquidityAmount);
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
        if (positionRecipient == address(0)) revert ZeroAddress();
        if (s.makers[posId].liquidity == 0) revert NonMakerPosition();
        PerpLiquidationLogic.backstopMaker(s, POOL_ID, posId, marginIn, positionRecipient);
        if (positionRecipient != posOwner) _updatePositionOwner(posId, posOwner, positionRecipient);
    }

    /// @inheritdoc IPerp
    function openTaker(OpenTakerParams calldata params) external returns (uint256 posId) {
        _checkDeadline(params.deadline);
        _validateMarginInput(params.margin);
        if (params.holder == address(0)) revert ZeroAddress();
        posId = PerpLogic.openTaker(s, POOL_ID, params);
        _updatePositionOwner(posId, address(0), params.holder);
    }

    /// @inheritdoc IPerp
    function adjustTaker(AdjustTakerParams calldata params) external {
        _checkDeadline(params.deadline);
        address posOwner = _positionOwner(params.posId);
        if (msg.sender != posOwner) revert UnauthorizedCaller();
        if (s.makers[params.posId].liquidity != 0) revert NonTakerPosition();
        if (params.reduceOnly) _checkReduceOnly(s.positions[params.posId].delta.amount0(), params.perpDelta);
        bool closed = PerpLogic.adjustTaker(s, POOL_ID, params, posOwner);
        if (closed) _updatePositionOwner(params.posId, posOwner, address(0));
    }

    /// @inheritdoc IPerp
    function liquidateTaker(uint256 posId, address liquidationFeeRecipient, uint128 perpAmount) external {
        // May revert if a full liquidation closes the position and the owner cannot receive USDC.
        address posOwner = _positionOwner(posId);
        if (s.makers[posId].liquidity != 0) revert NonTakerPosition();
        bool closed =
            PerpLiquidationLogic.liquidateTaker(s, POOL_ID, posId, posOwner, liquidationFeeRecipient, perpAmount);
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
        if (positionRecipient == address(0)) revert ZeroAddress();
        if (s.makers[posId].liquidity != 0) revert NonTakerPosition();
        PerpLiquidationLogic.backstopTaker(s, POOL_ID, posId, marginIn, positionRecipient);
        if (positionRecipient != posOwner) _updatePositionOwner(posId, posOwner, positionRecipient);
    }

    function _checkDeadline(uint64 deadline) internal view {
        if (block.timestamp > deadline) revert DeadlineExpired();
    }

    /// @dev Checks if delta reduces the perp position.
    function _checkReduceOnly(int128 positionPreDelta, int256 delta) internal pure {
        int256 positionPostDelta = int256(positionPreDelta) + delta;

        // Revert if delta increases the perp position.
        if (FixedPointMathLib.abs(positionPostDelta) > FixedPointMathLib.abs(int256(positionPreDelta))) {
            revert ReduceOnlyViolated();
        }

        // Revert if delta changes the sign of the perp position.
        if (positionPostDelta != 0 && (positionPostDelta > 0) != (positionPreDelta > 0)) revert ReduceOnlyViolated();
    }

    function _validateMarginInput(uint128 margin) internal pure {
        if (margin > uint128(type(int128).max)) revert MarginTooHigh();
    }

    /// @inheritdoc IPerp
    function setPermissionlessDonationsEnabled(bool enabled) external onlyOwner {
        s.permissionlessDonationsEnabled = enabled;
        emit PermissionlessDonationsEnabledSet(enabled);
    }

    /// @inheritdoc IPerp
    function donate(uint128 amount) external {
        if (!s.permissionlessDonationsEnabled && msg.sender != owner()) revert DonationsRestricted();
        if (amount == 0) revert ZeroAmount();
        PerpLogic.donate(s, amount);
    }

    /* GOVERNANCE */

    /// @inheritdoc IPerp
    function setWithdrawalController(address newController) external onlyGovernor notAbdicated {
        s.withdrawalController = newController;
        emit SetWithdrawalController(newController);
    }

    /// @inheritdoc IPerp
    function lowerTvlCap(uint256 newTvlCap) external onlyOwner {
        if (newTvlCap >= s.tvlCap) revert AmountNotDecreased();
        s.tvlCap = newTvlCap;
        emit SetTvlCap(newTvlCap);
    }

    /// @inheritdoc IPerp
    function setTvlCap(uint256 newTvlCap) external onlyGovernor notAbdicated {
        s.tvlCap = newTvlCap;
        emit SetTvlCap(newTvlCap);
    }

    /// @inheritdoc IPerp
    function setGovernor(address newGovernor) external onlyGovernor notAbdicated {
        if (newGovernor == address(0)) revert ZeroAddress();
        s.governor = newGovernor;
        emit SetGovernor(newGovernor);
    }

    /// @inheritdoc IPerp
    function setEmaWindow(uint24 newEmaWindow) external onlyOwner {
        if (newEmaWindow == 0) revert EmaWindowTooLow();
        Snapshot memory snap = PerpLogic.accrue(s, POOL_ID);
        s.emaWindow = newEmaWindow;
        PerpLogic.refreshRatesAndEmas(s, POOL_ID, snap.spots, snap.emas);
        emit SetEmaWindow(newEmaWindow);
    }

    /// @inheritdoc IPerp
    /// @dev Deliberately does not accrue: accrual reads the beacon, and that read reverts while the current
    /// observation is stale - raising latency must remain callable exactly then. Lazy accrual never subdivides
    /// idle intervals, so the skipped settlement is consistent with every other idle period.
    function setLatency(uint32 newLatency) external onlyOwner {
        s.latency = newLatency;
        emit SetLatency(newLatency);
    }

    /// @inheritdoc IPerp
    function touch() external {
        PerpLogic.touch(s, POOL_ID);
    }

    /* UNISWAP V4 UNLOCK CALLBACK */

    function unlockCallback(bytes calldata data) external override returns (bytes memory encodedDelta) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();

        (uint8 action, bytes memory encodedParams) = abi.decode(data, (uint8, bytes));

        Delta balanceDelta;
        Delta feeDelta;

        if (action == MODIFY_LIQUIDITY) {
            (balanceDelta, feeDelta) =
                POOL_MANAGER.modifyLiquidity(poolKey(), abi.decode(encodedParams, (LiqParams)), "");
        } else if (action == SWAP) {
            balanceDelta = POOL_MANAGER.swap(poolKey(), abi.decode(encodedParams, (SwapParams)), "");
        } else {
            revert InvalidCallbackAction();
        }

        int256 currency0Delta = balanceDelta.amount0();
        int256 currency1Delta = balanceDelta.amount1();

        if (currency0Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_0.toId(), uint256(currency0Delta));
        else if (currency0Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_0.toId(), uint256(-currency0Delta));

        if (currency1Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_1.toId(), uint256(currency1Delta));
        else if (currency1Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_1.toId(), uint256(-currency1Delta));

        return action == MODIFY_LIQUIDITY ? abi.encode(balanceDelta, feeDelta) : abi.encode(balanceDelta);
    }
}
