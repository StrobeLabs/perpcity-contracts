// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Events.sol";
import "./libraries/Constants.sol";
import "./libraries/Structs.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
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
/// @dev FEES
/// Creator and protocol fees accrue in this contract. Creator fees are governed by the fee module. The protocol fee is
/// cached from the ProtocolFeeManager and can be refreshed with syncProtocolFee().
///
/// @dev TOKENIZED POSITIONS
/// Each position is represented by an ERC-721. The owner or an approved operator may adjust the position. Liquidation
/// and backstop entry points are permissionless and transfer or burn the NFT only when the underlying health checks
/// in PerpLogic allow it.

contract Perp is IUnlockCallback, ERC721, Ownable {
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;

    uint256 public immutable EMA_WINDOW;
    PoolId public immutable POOL_ID;
    Currency public immutable CURRENCY_0;
    Currency public immutable CURRENCY_1;
    IHooks public immutable HOOKS;

    string internal name_;
    string internal symbol_;
    string internal tokenUri_;

    PerpStorage internal s;
    Modules public modules;

    uint256 public nextPosId;
    uint256 public protocolFee;
    uint256 public timelock;
    uint256 public ownerEpoch;
    mapping(bytes => uint256) public executableAt;
    mapping(bytes => uint256) public pendingEpoch;
    mapping(bytes4 => bool) public abdicated;

    constructor(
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
    ) {
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        protocolFee = _protocolFee;
        // Start with a nonzero admin delay so an action can never be queued and executed in the same block, and so
        // setTimelock cannot lower it below MIN_TIMELOCK (rd1-L-05).
        timelock = MIN_TIMELOCK;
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
        // A pending entry only blocks resubmission when it belongs to the current owner epoch. Entries left behind by a
        // previous owner are stale (see _consumeTimelock) and may be overwritten by the new owner (rd2-I-05).
        if (executableAt[data] != 0 && pendingEpoch[data] == ownerEpoch) revert DataAlreadyPending();
        bytes4 selector = bytes4(data);
        executableAt[data] = block.timestamp + timelock;
        pendingEpoch[data] = ownerEpoch;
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
        // An action queued under a previous owner does not survive an ownership change (rd2-I-05).
        if (pendingEpoch[msg.data] != ownerEpoch) revert StaleOwnerEpoch();
        if (block.timestamp < executableAt[msg.data]) revert TimelockNotExpired();
        if (abdicated[msg.sig]) revert Abdicated();

        executableAt[msg.data] = 0;
        emit Accept(msg.sig, msg.data);
    }

    /// @dev All Solady ownership paths (transfer, renounce, two-step handover completion) route through _setOwner, but
    /// _initializeOwner does not, so bumping the epoch here invalidates every action queued under the previous owner
    /// without affecting market construction (rd2-I-05).
    function _setOwner(address newOwner) internal override {
        unchecked {
            ownerEpoch++;
        }
        super._setOwner(newOwner);
    }

    function abdicate(bytes4 selector) external {
        _consumeTimelock();
        abdicated[selector] = true;
        emit Abdicate(selector);
    }

    function setTimelock(uint256 newTimelock) external {
        _consumeTimelock();
        if (newTimelock < MIN_TIMELOCK) revert TimelockTooLow();
        timelock = newTimelock;
        emit SetTimelock(newTimelock);
    }

    /// @dev Reject a replacement module that is a zero address, an EOA, or any address without deployed code before it
    /// is stored (rd3-L-08). Each setter additionally trial-calls the module's primary interface function with
    /// representative in-domain inputs, so a contract that does not implement the expected interface reverts here rather
    /// than bricking dependent operations (opens, swaps, exits, liquidations) once installed.
    function _requireDeployed(address module) private view {
        if (module.code.length == 0) revert InvalidModule();
    }

    function setBeacon(IBeacon newBeacon) external {
        _consumeTimelock();
        _requireDeployed(address(newBeacon));
        try newBeacon.index() returns (uint256) {} catch { revert InvalidModule(); }
        modules.beacon = newBeacon;
        emit SetBeacon(address(newBeacon));
    }

    function setPricingModule(IPricing newPricing) external {
        _consumeTimelock();
        _requireDeployed(address(newPricing));
        try newPricing.fairPrice(Q96, Q96, Q96, Q96) returns (uint256) {} catch { revert InvalidModule(); }
        modules.pricing = newPricing;
        emit SetPricingModule(address(newPricing));
    }

    function setFundingModule(IFunding newFunding) external {
        _consumeTimelock();
        _requireDeployed(address(newFunding));
        PricePair memory probe = PricePair({ammPrice: uint128(Q96), index: uint128(Q96)});
        try newFunding.funding(probe, probe) returns (int88) {} catch { revert InvalidModule(); }
        modules.funding = newFunding;
        emit SetFundingModule(address(newFunding));
    }

    function setFeesModule(IFees newFees) external {
        _consumeTimelock();
        _requireDeployed(address(newFees));
        try newFees.liqFee() returns (uint24) {} catch { revert InvalidModule(); }
        modules.fees = newFees;
        emit SetFeesModule(address(newFees));
    }

    function setMarginRatiosModule(IMarginRatios newMarginRatios) external {
        _consumeTimelock();
        _requireDeployed(address(newMarginRatios));
        try newMarginRatios.takerMarginRatios() returns (uint24, uint24, uint24) {}
        catch { revert InvalidModule(); }
        modules.marginRatios = newMarginRatios;
        emit SetMarginRatiosModule(address(newMarginRatios));
    }

    function setPriceImpactModule(IPriceImpact newPriceImpact) external {
        _consumeTimelock();
        _requireDeployed(address(newPriceImpact));
        try newPriceImpact.sqrtPriceBounds(Q96, Q96, Q96, Q96) returns (uint256, uint256) {}
        catch { revert InvalidModule(); }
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
