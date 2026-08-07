// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Events.sol";
import "./libraries/Constants.sol";
import "./libraries/Structs.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
import {PerpPreviewLogic} from "./libraries/PerpPreviewLogic.sol";
import {PerpLiquidationLogic} from "./libraries/PerpLiquidationLogic.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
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
/// The market is backed by a dedicated Uniswap V4 pool. During maker, taker, liquidation, donation, and settlement
/// flows, PerpLogic calls the Uniswap V4 PoolManager through unlock(). This contract receives the unlock callback,
/// performs the requested pool operation, and mints or burns PoolManager claim balances to settle accounting-token
/// deltas.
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
/// setBeacon switches the index oracle without reseeding EMA state: the index EMA deliberately
/// carries the old beacon's history and converges to the new beacon's index over ~EMA_WINDOW, so
/// EMA-derived pricing and funding transition smoothly rather than jumping at the switch. The
/// admin is responsible (consistent with the module trust model) for only migrating between
/// beacons with compatible scales and price levels, and for avoiding migrations during stressed
/// markets, since an index jump distorts mark, funding, and health checks until the EMA converges.
///
/// @dev TIMELOCKED ADMIN
/// Module addresses, the timelock duration, and selector abdications are managed through a timelock. The owner submits
/// the exact calldata with submit(), waits until executableAt[data], then calls the function. The owner may revoke a
/// pending action before execution. A selector may also be abdicated, permanently disabling that timelocked function.
/// Timelock delay intentionally starts at 0, so initial timelocked actions are executable immediately until updated.
/// Submitted calldata is not validated until execution, so malformed calldata or calldata whose runtime conditions are
/// no longer satisfied may still revert after the timelock has elapsed.
/// Pending actions are keyed only by raw calldata and are not bound to the submitting owner. Because ownership transfer,
/// handover, and renounce paths are inherited from Solady Ownable and do not clear executableAt, pending actions survive
/// ownership changes and may be executed after a new owner takes control.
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
/// calls. Liquidation may fail if the position owner cannot receive USDC; backstopping is intended to remain
/// available for these positions once they fall below the backstop threshold.

contract Perp is IUnlockCallback, Ownable {
    using SafeCastLib for *;

    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    /// @dev Routes every external USDC payout; the zero address disables routing (payouts wire directly).
    /// Rotatable by the governor so a market is never locked into one controller implementation.
    address public withdrawalController;
    /// @notice Delayed-authority for this market: loosens withdrawal protections and rotates the controller.
    /// Each market creator supplies its own, so no protocol-wide role governs third-party markets.
    address public governor;

    uint256 public immutable EMA_WINDOW;
    PoolId public immutable POOL_ID;
    Currency public immutable CURRENCY_0;
    Currency public immutable CURRENCY_1;
    IHooks public immutable HOOKS;

    /// @dev Canonical active-position ownership; the zero address means no active position exists for that ID.
    mapping(uint256 => address) public positionOwner;

    PerpStorage internal s;
    Modules public modules;

    uint256 public nextPosId;
    uint256 public protocolFee;
    /// @dev Intentionally starts at 0, so initial timelocked actions are executable immediately until updated.
    uint256 public timelock;
    mapping(bytes => uint256) public executableAt;
    mapping(bytes4 => bool) public abdicated;
    /// @dev When false (the default), only the market owner may donate; when true, anyone may.
    bool public permissionlessDonationsEnabled;

    constructor(
        IProtocolFeeManager protocolFeeManager,
        uint256 _protocolFee,
        address owner,
        address governor_,
        address withdrawalController_,
        Modules memory _modules,
        PoolKey memory _poolKey,
        uint24 emaWindow,
        uint128 index
    ) {
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        governor = governor_;
        withdrawalController = withdrawalController_;
        s.tvlCap = type(uint256).max;
        protocolFee = _protocolFee;
        _initializeOwner(owner);

        modules = _modules;
        POOL_ID = _poolKey.toId();
        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        HOOKS = _poolKey.hooks;

        EMA_WINDOW = emaWindow;
        s.emas = PricePair({ammPrice: index, index: index});
        s.rates.lastTouch = uint40(block.timestamp);
        s.rates.lastMark = PerpLogic.markPrice(modules.pricing, s.emas, s.emas);
        nextPosId = 1;
    }

    /* POOL STATE VIEW */

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, HOOKS);
    }

    function positions(uint256 posId) external view returns (Position memory) {
        return s.positions[posId];
    }

    function makerDetails(uint256 posId) external view returns (Maker memory) {
        return s.makers[posId];
    }

    function takerDetails(uint256 posId) external view returns (Taker memory) {
        return s.takers[posId];
    }

    /// @notice Read-only settled preview of a position's current economic state: margin with pending LP fees,
    /// funding, and utilization settled to now, plus value, PnL, equity, and health flags. Uses the same lazy-accrual
    /// math the write paths settle with; raw getters above return stored (unsettled) state.
    function previewPosition(uint256 posId) external view returns (PositionPreview memory) {
        if (!_positionExists(posId)) revert PositionDoesNotExist();
        return PerpPreviewLogic.previewPosition(s, env(), posId);
    }

    function feeFund() external view returns (FeeFund memory) {
        return s.feeFund;
    }

    function solvencyState() external view returns (SolvencyState memory) {
        return s.solvencyState;
    }

    function openInterest() external view returns (OpenInterest memory) {
        return s.oi;
    }

    function capacity() external view returns (Capacity memory) {
        return s.cap;
    }

    /// @notice The market's accounted USDC custody: totalMargin plus the insurance/creator/protocol fee
    /// buckets. Fresh ingress is admitted only while this stays within the market's TVL hard cap. Escrowed
    /// claims are treated as already exited, and raw USDC transfers are never counted.
    function accountedTvl() external view returns (uint256 tvl) {
        FeeFund memory fees = s.feeFund;
        tvl = uint256(s.solvencyState.totalMargin) + uint256(fees.insurance) + uint256(fees.creatorFees)
            + uint256(fees.protocolFees);
    }

    /// @notice Hard cap on the market's accounted TVL; fresh USDC ingress above it reverts.
    function tvlCap() external view returns (uint256) {
        return s.tvlCap;
    }

    function rates() external view returns (Rates memory) {
        return s.rates;
    }

    function cumulatives() external view returns (Cumulatives memory) {
        return s.cumls;
    }

    function poolState() external view returns (int24 tick, uint160 sqrtPrice, uint256 ammPrice, uint128 liquidity) {
        (sqrtPrice, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        ammPrice = FixedPointMathLib.fullMulDivN(sqrtPrice, sqrtPrice, Q96_RES);
        liquidity = StateLibrary.getLiquidity(POOL_MANAGER, POOL_ID);
    }

    function env() internal view returns (Env memory) {
        return Env({
            modules: modules,
            poolId: POOL_ID,
            emaWindow: EMA_WINDOW,
            protocolFee: protocolFee,
            withdrawalController: withdrawalController
        });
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

    /* TIMELOCKED FUNCTIONALITY */

    function submit(bytes calldata data) external onlyOwner {
        if (executableAt[data] != 0) revert DataAlreadyPending();
        bytes4 selector = bytes4(data);
        executableAt[data] = block.timestamp + timelock;
        emit Submit(selector, data, executableAt[data]);
    }

    function revoke(bytes calldata data) external onlyOwner {
        if (executableAt[data] == 0) revert DataNotTimelocked();
        executableAt[data] = 0;
        bytes4 selector = bytes4(data);
        emit Revoke(msg.sender, selector, data);
    }

    function _consumeTimelock() internal {
        if (executableAt[msg.data] == 0) revert DataNotTimelocked();
        if (block.timestamp < executableAt[msg.data]) revert TimelockNotExpired();
        if (abdicated[msg.sig]) revert Abdicated();

        executableAt[msg.data] = 0;
        emit Accept(msg.sig, msg.data);
    }

    function abdicate(bytes4 selector) external {
        _consumeTimelock();
        abdicated[selector] = true;
        emit Abdicate(selector);
    }

    function setTimelock(uint256 newTimelock) external {
        _consumeTimelock();
        timelock = newTimelock;
        emit SetTimelock(newTimelock);
    }

    /// @dev Migrates the market to a new beacon. Accrual runs against the old beacon first, so all
    /// funding and utilization up to the switch settles on old-beacon state; rates are then
    /// refreshed from the new beacon's spot index combined with the pre-switch index EMA.
    ///
    /// The EMA carryover is intentional: the index EMA encodes historical oracle state and blends
    /// toward the new beacon's index over ~EMA_WINDOW, so EMA-derived pricing and funding
    /// transition smoothly instead of jumping discontinuously at the switch.
    ///
    /// Operational constraints: only migrate to a beacon whose index uses the same scale/units and
    /// whose price level is economically compatible with the old beacon's. A large index jump
    /// produces transient mark/funding distortion — and correspondingly distorted health checks —
    /// until the EMA converges, so beacon switches should not be performed during stressed or
    /// highly skewed markets.
    function setBeacon(IBeacon newBeacon) external {
        _consumeTimelock();
        Snapshot memory snap = PerpLogic.accrue(s, env());
        modules.beacon = newBeacon;
        snap.spots.index = newBeacon.index().toUint128();
        PerpLogic.refreshRatesAndEmas(s, env(), snap.spots, snap.emas);
        emit SetBeacon(address(newBeacon));
    }

    function setPricingModule(IPricing newPricing) external {
        _consumeTimelock();
        Snapshot memory snap = PerpLogic.accrue(s, env());
        modules.pricing = newPricing;
        PerpLogic.refreshRatesAndEmas(s, env(), snap.spots, snap.emas);
        emit SetPricingModule(address(newPricing));
    }

    function setFundingModule(IFunding newFunding) external {
        _consumeTimelock();
        Snapshot memory snap = PerpLogic.accrue(s, env());
        modules.funding = newFunding;
        PerpLogic.refreshRatesAndEmas(s, env(), snap.spots, snap.emas);
        emit SetFundingModule(address(newFunding));
    }

    function setFeesModule(IFees newFees) external {
        _consumeTimelock();
        Snapshot memory snap = PerpLogic.accrue(s, env());
        modules.fees = newFees;
        PerpLogic.refreshRatesAndEmas(s, env(), snap.spots, snap.emas);
        emit SetFeesModule(address(newFees));
    }

    function setMarginRatiosModule(IMarginRatios newMarginRatios) external {
        _consumeTimelock();
        Snapshot memory snap = PerpLogic.accrue(s, env());
        modules.marginRatios = newMarginRatios;
        PerpLogic.refreshRatesAndEmas(s, env(), snap.spots, snap.emas);
        emit SetMarginRatiosModule(address(newMarginRatios));
    }

    function setPriceImpactModule(IPriceImpact newPriceImpact) external {
        _consumeTimelock();
        Snapshot memory snap = PerpLogic.accrue(s, env());
        modules.priceImpact = newPriceImpact;
        PerpLogic.refreshRatesAndEmas(s, env(), snap.spots, snap.emas);
        emit SetPriceImpactModule(address(newPriceImpact));
    }

    /* FEES */

    function collectCreatorFees(address recipient) external onlyOwner {
        uint80 creatorFees = s.feeFund.creatorFees;
        s.feeFund.creatorFees = 0;
        PerpLogic.releasePayout(env(), recipient, creatorFees);
        emit CreatorFeesCollected(creatorFees, recipient);
    }

    function collectProtocolFees(address recipient) external {
        if (!PROTOCOL_FEE_MANAGER.canCollectProtocolFees(msg.sender)) revert UnauthorizedCaller();
        uint80 protocolFees = s.feeFund.protocolFees;
        s.feeFund.protocolFees = 0;
        PerpLogic.releasePayout(env(), recipient, protocolFees);
        emit ProtocolFeesCollected(protocolFees, recipient);
    }

    function syncProtocolFee() external {
        protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();
        emit ProtocolFeeSynced(protocolFee);
    }

    /* MARKET ENTRY POINTS */

    function openMaker(OpenMakerParams calldata params) external returns (uint256 posId) {
        _validateMarginInput(params.margin);
        posId = nextPosId++;
        if (params.holder == address(0)) revert ZeroAddress();
        _updatePositionOwner(posId, address(0), params.holder);
        PerpLogic.openMaker(s, env(), posId, params);
    }

    function adjustMaker(AdjustMakerParams calldata params) external {
        address posOwner = _positionOwner(params.posId);
        if (msg.sender != posOwner) revert UnauthorizedCaller();
        if (s.makers[params.posId].liquidity == 0) revert NonMakerPosition();
        bool closed = PerpLogic.adjustMaker(s, env(), params, posOwner);
        if (closed) _updatePositionOwner(params.posId, posOwner, address(0));
    }

    function liquidateMaker(uint256 posId, address liquidationFeeRecipient, uint128 liquidityAmount) external {
        // May revert if a full liquidation closes the position and the owner cannot receive USDC.
        address posOwner = _positionOwner(posId);
        if (s.makers[posId].liquidity == 0) revert NonMakerPosition();
        bool closed =
            PerpLiquidationLogic.liquidateMaker(s, env(), posId, posOwner, liquidationFeeRecipient, liquidityAmount);
        if (closed) _updatePositionOwner(posId, posOwner, address(0));
    }

    /// @dev marginIn is capped at type(int128).max because collateral transfers and margin-delta events are signed.
    /// Backstopping is the only operation that may reassign an active position without the current owner's
    /// authorization; ownership is reassigned only after the backstop accounting succeeds, and is left untouched
    /// when the recipient is already the owner.
    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        _validateMarginInput(marginIn);
        address posOwner = _positionOwner(posId);
        if (positionRecipient == address(0)) revert ZeroAddress();
        if (s.makers[posId].liquidity == 0) revert NonMakerPosition();
        PerpLiquidationLogic.backstopMaker(s, env(), posId, marginIn, positionRecipient);
        if (positionRecipient != posOwner) _updatePositionOwner(posId, posOwner, positionRecipient);
    }

    function openTaker(OpenTakerParams calldata params) external returns (uint256 posId) {
        _validateMarginInput(params.margin);
        posId = nextPosId++;
        if (params.holder == address(0)) revert ZeroAddress();
        _updatePositionOwner(posId, address(0), params.holder);
        PerpLogic.openTaker(s, env(), posId, params);
    }

    function adjustTaker(AdjustTakerParams calldata params) external {
        address posOwner = _positionOwner(params.posId);
        if (msg.sender != posOwner) revert UnauthorizedCaller();
        if (s.makers[params.posId].liquidity != 0) revert NonTakerPosition();
        bool closed = PerpLogic.adjustTaker(s, env(), params, posOwner);
        if (closed) _updatePositionOwner(params.posId, posOwner, address(0));
    }

    function liquidateTaker(uint256 posId, address liquidationFeeRecipient, uint128 perpAmount) external {
        // May revert if a full liquidation closes the position and the owner cannot receive USDC.
        address posOwner = _positionOwner(posId);
        if (s.makers[posId].liquidity != 0) revert NonTakerPosition();
        bool closed =
            PerpLiquidationLogic.liquidateTaker(s, env(), posId, posOwner, liquidationFeeRecipient, perpAmount);
        if (closed) _updatePositionOwner(posId, posOwner, address(0));
    }

    /// @dev marginIn is capped at type(int128).max because collateral transfers and margin-delta events are signed.
    /// Backstopping is the only operation that may reassign an active position without the current owner's
    /// authorization; ownership is reassigned only after the backstop accounting succeeds, and is left untouched
    /// when the recipient is already the owner.
    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        _validateMarginInput(marginIn);
        address posOwner = _positionOwner(posId);
        if (positionRecipient == address(0)) revert ZeroAddress();
        if (s.makers[posId].liquidity != 0) revert NonTakerPosition();
        PerpLiquidationLogic.backstopTaker(s, env(), posId, marginIn, positionRecipient);
        if (positionRecipient != posOwner) _updatePositionOwner(posId, posOwner, positionRecipient);
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert NotGovernor();
        _;
    }

    function _validateMarginInput(uint128 margin) internal pure {
        if (margin > uint128(type(int128).max)) revert MarginTooHigh();
    }

    function setPermissionlessDonationsEnabled(bool enabled) external onlyOwner {
        permissionlessDonationsEnabled = enabled;
        emit PermissionlessDonationsEnabledSet(enabled);
    }

    function donate(uint128 amount) external {
        if (!permissionlessDonationsEnabled && msg.sender != owner()) revert DonationsRestricted();
        if (amount == 0) revert ZeroAmount();
        PerpLogic.donate(s, amount);
    }

    /// @notice Rotates the market's withdrawal controller. New payouts route through the new controller;
    /// the old one keeps custody of its pending claims, which stay releasable there under its own guardian
    /// and governor, so no claim migration is required.
    function setWithdrawalController(address newController) external onlyGovernor {
        withdrawalController = newController;
        emit WithdrawalControllerSet(newController);
    }

    /// @notice Lowers the market's TVL hard cap. Owner only, immediate: capping exposure is a restriction.
    /// TVL already above the new cap only blocks fresh ingress; it never forces exits or affects payouts.
    function lowerTvlCap(uint256 newTvlCap) external onlyOwner {
        if (newTvlCap >= s.tvlCap) revert AmountNotDecreased();
        s.tvlCap = newTvlCap;
        emit TvlCapSet(newTvlCap);
    }

    /// @notice Sets the market's TVL hard cap. Raises only happen through the governor; the owner lowers
    /// immediately via lowerTvlCap.
    function setTvlCap(uint256 newTvlCap) external onlyGovernor {
        s.tvlCap = newTvlCap;
        emit TvlCapSet(newTvlCap);
    }

    /// @notice Hands this market's delayed authority to a successor governor.
    function setGovernor(address newGovernor) external onlyGovernor {
        if (newGovernor == address(0)) revert ZeroAddress();
        governor = newGovernor;
        emit GovernorSet(newGovernor);
    }

    function touch() external {
        PerpLogic.touch(s, env());
    }

    /* UNISWAP V4 UNLOCK CALLBACK */

    function unlockCallback(bytes calldata data) external returns (bytes memory encodedDelta) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();

        (uint8 action, bytes memory encodedParams) = abi.decode(data, (uint8, bytes));

        Delta balanceDelta;
        Delta feeDelta;

        if (action == MODIFY_LIQUIDITY) {
            (balanceDelta, feeDelta) =
                POOL_MANAGER.modifyLiquidity(poolKey(), abi.decode(encodedParams, (LiqParams)), "");
        } else if (action == SWAP) {
            balanceDelta = POOL_MANAGER.swap(poolKey(), abi.decode(encodedParams, (SwapParams)), "");
        } else if (action == DONATE) {
            balanceDelta = POOL_MANAGER.donate(poolKey(), 0, abi.decode(encodedParams, (uint256)), "");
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
