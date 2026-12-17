// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Events.sol";
import "./libraries/Constants.sol";
import "./libraries/Structs.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @dev OVERVIEW
/// This contract manages a single perp market. It owns the market's persistent state, exposes the user and admin entry
/// points, tokenizes positions as ERC-721s, and implements the Uniswap V4 unlock callback used by PerpLogic. Most
/// market accounting and risk logic is delegated to PerpLogic, where the perp mechanics are documented in detail.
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
/// @dev TIMELOCKED ADMIN
/// Module addresses, the timelock duration, and selector abdications are managed through a timelock. The owner submits
/// the exact calldata with submit(), waits until executableAt[data], then calls the function. The owner may revoke a
/// pending action before execution. A selector may also be abdicated, permanently disabling that timelocked function.
/// Submitted calldata is not validated until execution, so malformed calldata or calldata whose runtime conditions are
/// no longer satisfied may still revert after the timelock has elapsed.
///
/// @dev UUPS UPGRADES
/// Markets are initialized ERC-1967 proxies. The implementation is locked against initialization and upgrades are
/// authorized immediately by the current owner, without submission or a delay. Abdicating upgradeToAndCall permanently
/// disables future upgrades.
/// Future implementations must preserve this storage layout and the Solady ERC-721 and ownership storage namespaces.
///
/// @dev FEES
/// Creator and protocol fees accrue in this contract. Creator fees are governed by the fee module. The protocol fee is
/// cached from the ProtocolFeeManager and can be refreshed with syncProtocolFee().
///
/// @dev TOKENIZED POSITIONS
/// Each position is represented by an ERC-721. The owner or an approved operator may adjust the position. Liquidation
/// and backstop entry points are permissionless and transfer or burn the NFT only when the underlying health checks
/// in PerpLogic allow it.

contract Perp is IUnlockCallback, ERC721, Ownable, Initializable, UUPSUpgradeable {
    string internal name_;
    string internal symbol_;
    string internal tokenUri_;

    PerpStorage internal s;
    Modules public modules;

    uint256 public nextPosId;
    uint256 public protocolFee;
    uint256 public timelock;
    mapping(bytes => uint256) public executableAt;
    mapping(bytes4 => bool) public abdicated;

    // Keep market configuration in proxy storage. Append new fields after the existing layout.
    IProtocolFeeManager public PROTOCOL_FEE_MANAGER;
    uint256 public EMA_WINDOW;
    PoolId public POOL_ID;
    Currency public CURRENCY_0;
    Currency public CURRENCY_1;
    IHooks public HOOKS;

    /// @notice Locks the implementation; markets must be initialized through an ERC-1967 proxy.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes a new market atomically during proxy deployment.
    /// @dev Callable once, only through an active ERC-1967 proxy. The factory validates the initial price and EMA window.
    /// @param protocolFeeManager The protocol fee manager used by this market.
    /// @param _protocolFee The initial cached protocol fee.
    /// @param owner The initial market owner, upgrade authority, and timelock proposer.
    /// @param _name The position token name.
    /// @param _symbol The position token symbol.
    /// @param _tokenUri The position token URI.
    /// @param _modules The trusted market modules.
    /// @param _poolKey The market's dedicated Uniswap V4 pool key.
    /// @param emaWindow The EMA window in seconds.
    /// @param index The initial index scaled by 2^96.
    function initialize(
        IProtocolFeeManager protocolFeeManager,
        uint256 _protocolFee,
        address owner,
        string memory _name,
        string memory _symbol,
        string memory _tokenUri,
        Modules memory _modules,
        PoolKey memory _poolKey,
        uint24 emaWindow,
        uint128 index
    ) external initializer onlyProxy {
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        protocolFee = _protocolFee;
        _initializeOwner(owner);

        name_ = _name;
        symbol_ = _symbol;
        tokenUri_ = _tokenUri;

        modules = _modules;
        POOL_ID = _poolKey.toId();
        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        HOOKS = _poolKey.hooks;

        EMA_WINDOW = emaWindow;
        s.emas = PricePair({ammPrice: index, index: index});
        s.rates.lastTouch = uint40(block.timestamp);
        nextPosId = 1;
    }

    /// @inheritdoc UUPSUpgradeable
    /// @dev Only the current owner may upgrade, without a timelock submission or delay. Upgrade abdication is permanent.
    function _authorizeUpgrade(address) internal view override onlyOwner {
        if (abdicated[msg.sig]) revert Abdicated();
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
        return Env({modules: modules, poolId: POOL_ID, emaWindow: EMA_WINDOW, protocolFee: protocolFee});
    }

    /* ERC-721 METADATA */

    function name() public view override returns (string memory) {
        return name_;
    }

    function symbol() public view override returns (string memory) {
        return symbol_;
    }

    function tokenURI(uint256) public view override returns (string memory) {
        return tokenUri_;
    }

    function setName(string calldata newName) external onlyOwner {
        name_ = newName;
        emit SetName(newName);
    }

    function setSymbol(string calldata newSymbol) external onlyOwner {
        symbol_ = newSymbol;
        emit SetSymbol(newSymbol);
    }

    function setTokenURI(string calldata newTokenUri) external onlyOwner {
        tokenUri_ = newTokenUri;
        emit SetTokenURI(newTokenUri);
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

    function setBeacon(IBeacon newBeacon) external {
        _consumeTimelock();
        modules.beacon = newBeacon;
        emit SetBeacon(address(newBeacon));
    }

    function setPricingModule(IPricing newPricing) external {
        _consumeTimelock();
        modules.pricing = newPricing;
        emit SetPricingModule(address(newPricing));
    }

    function setFundingModule(IFunding newFunding) external {
        _consumeTimelock();
        modules.funding = newFunding;
        emit SetFundingModule(address(newFunding));
    }

    function setFeesModule(IFees newFees) external {
        _consumeTimelock();
        modules.fees = newFees;
        emit SetFeesModule(address(newFees));
    }

    function setMarginRatiosModule(IMarginRatios newMarginRatios) external {
        _consumeTimelock();
        modules.marginRatios = newMarginRatios;
        emit SetMarginRatiosModule(address(newMarginRatios));
    }

    function setPriceImpactModule(IPriceImpact newPriceImpact) external {
        _consumeTimelock();
        modules.priceImpact = newPriceImpact;
        emit SetPriceImpactModule(address(newPriceImpact));
    }

    /* FEES */

    function collectCreatorFees(address recipient) external onlyOwner {
        uint80 creatorFees = s.feeFund.creatorFees;
        SafeTransferLib.safeTransfer(USDC, recipient, creatorFees);
        s.feeFund.creatorFees = 0;
        emit CreatorFeesCollected(creatorFees, recipient);
    }

    function collectProtocolFees(address recipient) external {
        if (!PROTOCOL_FEE_MANAGER.canCollectProtocolFees(msg.sender)) revert UnauthorizedCaller();
        uint80 protocolFees = s.feeFund.protocolFees;
        SafeTransferLib.safeTransfer(USDC, recipient, protocolFees);
        s.feeFund.protocolFees = 0;
        emit ProtocolFeesCollected(protocolFees, recipient);
    }

    function syncProtocolFee() external {
        protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();
        emit ProtocolFeeSynced(protocolFee);
    }

    /// @notice Skims USDC above recorded margin and fee balances for `recipient`.
    /// @dev Requires owner-submitted calldata to pass the existing timelock and selector abdication gate.
    /// Does not accrue or change position balances, fee balances, or bad debt. Reverts when no surplus exists.
    /// @param recipient The nonzero address receiving the surplus.
    /// @return amount The unaccounted USDC transferred to the recipient.
    function skim(address recipient) external returns (uint256 amount) {
        _consumeTimelock();
        if (recipient == address(0)) revert ZeroAddress();
        FeeFund memory fees = s.feeFund;
        uint256 accounted = uint256(s.solvencyState.totalMargin) + uint256(fees.insurance) + uint256(fees.creatorFees)
            + uint256(fees.protocolFees);
        uint256 balance = SafeTransferLib.balanceOf(USDC, address(this));
        if (balance <= accounted) revert NoSurplus();
        amount = balance - accounted;
        SafeTransferLib.safeTransfer(USDC, recipient, amount);
        emit SurplusRecovered(recipient, amount);
    }

    /// @notice Transfers the market's entire USDC balance to LEGION_MASTER_WALLET.
    /// @dev Owner-only. Intended as the migration call of upgradeToAndCall, so the upgrade and recovery are atomic.
    /// Does not change position, margin, fee, or bad-debt accounting, so the market is insolvent afterwards.
    /// @return amount The USDC transferred.
    function recoverUsdc() external onlyOwner returns (uint256 amount) {
        amount = SafeTransferLib.balanceOf(USDC, address(this));
        SafeTransferLib.safeTransfer(USDC, LEGION_MASTER_WALLET, amount);
        emit UsdcRecovered(amount);
    }

    /* MARKET ENTRY POINTS */

    function openMaker(OpenMakerParams calldata params) external returns (uint256 posId) {
        posId = nextPosId++;
        _mint(params.holder, posId);
        PerpLogic.openMaker(s, env(), posId, params);
    }

    function adjustMaker(AdjustMakerParams calldata params) external {
        if (!_isApprovedOrOwner(msg.sender, params.posId)) revert UnauthorizedCaller();
        if (s.makers[params.posId].liquidity == 0) revert NonMakerPosition();
        bool burn = PerpLogic.adjustMaker(s, env(), params);
        if (burn) _burn(params.posId);
    }

    function liquidateMaker(uint256 posId, address liquidationFeeRecipient, uint128 liquidityAmount) external {
        if (!_exists(posId)) revert PositionDoesNotExist();
        if (s.makers[posId].liquidity == 0) revert NonMakerPosition();
        bool burn = PerpLogic.liquidateMaker(s, env(), posId, ownerOf(posId), liquidationFeeRecipient, liquidityAmount);
        if (burn) _burn(posId);
    }

    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        if (s.makers[posId].liquidity == 0) revert NonMakerPosition();
        PerpLogic.backstopMaker(s, env(), posId, marginIn, positionRecipient);
        _transfer(ownerOf(posId), positionRecipient, posId);
    }

    function openTaker(OpenTakerParams calldata params) external returns (uint256 posId) {
        posId = nextPosId++;
        _mint(params.holder, posId);
        PerpLogic.openTaker(s, env(), posId, params);
    }

    function adjustTaker(AdjustTakerParams calldata params) external {
        if (!_isApprovedOrOwner(msg.sender, params.posId)) revert UnauthorizedCaller();
        if (s.makers[params.posId].liquidity != 0) revert NonTakerPosition();
        bool burn = PerpLogic.adjustTaker(s, env(), params);
        if (burn) _burn(params.posId);
    }

    function liquidateTaker(uint256 posId, address liquidationFeeRecipient, uint128 perpAmount) external {
        if (!_exists(posId)) revert PositionDoesNotExist();
        if (s.makers[posId].liquidity != 0) revert NonTakerPosition();
        bool burn = PerpLogic.liquidateTaker(s, env(), posId, ownerOf(posId), liquidationFeeRecipient, perpAmount);
        if (burn) _burn(posId);
    }

    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        if (!_exists(posId)) revert PositionDoesNotExist();
        if (s.makers[posId].liquidity != 0) revert NonTakerPosition();
        PerpLogic.backstopTaker(s, env(), posId, marginIn, positionRecipient);
        _transfer(ownerOf(posId), positionRecipient, posId);
    }

    function donate(uint128 amount) external {
        PerpLogic.donate(s, amount);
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
