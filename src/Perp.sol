// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Events.sol";
import "./libraries/Constants.sol";
import "./libraries/SharedStructs.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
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

/// @dev GENERAL DEFINITIONS
/// * ammPrice: Price implied by this market's Uniswap V4 pool.
/// * index: External reference price provided by this market's beacon.
/// * markPrice: Estimated fair perp price produced by this market's Pricing module.
/// * margin: Settled USD collateral backing a position. PnL, funding, fees, and other cash flows are paid from and
///   credited to this balance.
///
/// * perpDelta: Net perp balance of a position. If negative, the position owes this amount of perps to the market.
/// * usdDelta: Net USD balance of a position. If negative, the position owes this amount of USD to the market.
///
/// * positionValue: Estimated fair value of a position's signed balances.
///   - Takers: |perpDelta| * markPrice
///   - Makers: |perpDelta| * markPrice + |usdDelta|
///
/// * liquidityValue: Estimated fair value of a maker liquidity position's AMM inventory.
///   - Makers: positionValue(getAmountsForLiquidity())
///
/// * unrealizedPnl:
///   - Takers: perpDelta * markPrice + usdDelta
///   - Makers: liquidityValue - positionValue
///
/// * equity: margin + unrealizedPnl - funding - fees
/// * marginRatio: equity / positionValue
///
/// @dev UNISWAP & AMM MECHANICS
/// This perp references a dedicated Uniswap V4 pool for pricing and liquidity mechanics.
///
/// When a market is created, two ERC20 accounting tokens are deployed and used to initialize the pool:
///   - currency0: represents perp contracts.
///   - currency1: represents USD.
///
/// These tokens are internal accounting units with no intended external value. They exist to represent balances used
/// for AMM pricing calculations. Users never receive or interact with accounting tokens directly.
///
/// All accounting-token inventory is held by the Uniswap V4 PoolManager. This contract receives and burns ERC6909
/// claim tokens from the PoolManager to track internal AMM balances as liquidity is modified, swaps execute, and
/// positions are settled.
///
/// User actions are routed through this contract:
///   1. PerpLogic computes the required liquidity, swap, or settlement deltas.
///   2. This contract enters the PoolManager unlock callback and applies the AMM operation.
///   3. Claim-token balances and position credits/debts are updated to reflect the resulting deltas.
///
/// @dev MAKER POSITIONS
/// Makers borrow assets from the market and supply them as passive Uniswap V4 liquidity within a specified price range.
/// In exchange, they earn LP fees from in-range taker volume and utilization-fee rewards from taker open interest that
/// consumes their provided capacity.
///
/// When opening a maker position, the maker borrows some combination of perps and USD from the market depending on the
/// chosen range and current AMM price:
///   - If the range is entirely above the price, the position consists only of perps. These perps act as inventory for
///     takers buying perps and paying USD as price moves upward through the range.
///   - If the range is entirely below the price, the position consists only of USD. This USD acts as inventory for
///     takers selling perps and receiving USD as price moves downward through the range.
///   - If the price lies inside the range, the position holds both perps and USD and provides inventory for both trade
///     directions.
///
/// The borrowed assets are recorded as position debt. The maker also receives a liquidity amount, L, representing the
/// AMM inventory claim for that range. As takers trade, this inventory changes continuously. The maker is effectively
/// the counterparty to taker flow and temporarily holds exposure equivalent to an opposite-side taker position.
///
/// To close a maker position, its liquidity must be reduced to zero. If AMM price movement leaves residual perp
/// exposure after liquidity removal, the maker is converted into a taker position that must be managed or closed
/// separately.
///
/// @dev TAKER POSITIONS
/// Takers buy or sell perps with leverage to take directional exposure.
///
/// Long positions have positive perpDelta: the taker buys perps for USD and later sells them to close. If price rises,
/// the taker sells for more USD and profits. If price falls, the taker receives less USD and loses.
///
/// Short positions have negative perpDelta: the taker borrows perps and sells them for USD. Later, they buy back perps
/// to repay the debt. If price falls, the repurchase is cheaper and the taker profits. If price rises, closing costs
/// more USD and the taker loses.
///
/// Trades execute through the AMM. The taker specifies a perp amount and an amount limit. After the swap, the position
/// records:
///   - perpDelta: net perps held or owed by the position.
///   - usdDelta: net USD held or owed by the position.
///
/// One balance is inventory held by the position and the other is debt owed to the market.
///
/// @dev FUNDING
/// Funding is a time-based payment between long and short perp exposure. The funding rate is returned by the market's
/// Funding module and is expressed per day per unit of perp notional. If the rate is positive, long exposure pays short
/// exposure. If the rate is negative, short exposure pays long exposure.
///
/// Funding incentivizes AMM price convergence toward the index. The exact calculation is module-defined, but generally
/// the rate should increase as AMM price moves above the index and decrease as AMM price moves below it.
///
/// Makers also pay or receive funding when their liquidity inventory creates impermanent perp exposure. That exposure
/// is accounted for using the same cumulative funding system as taker exposure.
///
/// Funding accrues continuously and is realized when a position is adjusted, closed, liquidated, or backstopped.
/// Unrealized funding still affects equity and can make a position liquidatable.
///
/// @dev FEES
/// Takers pay volume-based fees on swaps. Volume is the resulting absolute USD delta from the swap.
///
/// The following fees apply:
///   - Creator fee: reserved for the market owner.
///   - Insurance fee: credited to the insurance fund for bad debt coverage.
///   - LP fee: distributed through the AMM to in-range maker liquidity.
///   - Protocol fee: reserved for the protocol according to the ProtocolFeeManager.
///
/// Creator, insurance, and LP fees are returned by the market's Fees module. The protocol fee is read from the
/// ProtocolFeeManager and can be synced by this contract.
///
/// Opening fees are deducted from the taker's initial margin. Subsequent adjust and close operations settle additional
/// fees against the position's margin.
///
/// @dev UTILIZATION
/// Maker liquidity creates long and short capacity. Taker open interest consumes that capacity depending on direction.
/// Long taker exposure consumes long capacity; short taker exposure consumes short capacity.
///
/// Utilization is measured as openInterest / capacity for each side and is passed to the Fees module. The returned
/// utilization fee rates are charged to takers over time and credited to makers that supplied the consumed capacity.
///
/// A trade or liquidity removal reverts if it would leave long or short open interest above available capacity.
///
/// @dev MARGIN RATIOS, LIQUIDATIONS & BACKSTOPS
/// When a maker or taker opens a position, its margin ratio must exceed the initial margin ratio returned by the
/// MarginRatios module. Each position stores liquidation and backstop margin ratios at creation or conversion time.
///
/// If a position's margin ratio falls below its liquidation margin ratio, it can be liquidated. Liquidation closes or
/// converts the unsafe position and pays a liquidation fee, returned by the Fees module, to the liquidator.
///
/// If a position's margin ratio falls below its backstop margin ratio, another account can add margin through the
/// backstop path and receive the NFT representing that position. The added margin must restore the position above its
/// liquidation margin ratio.
///
/// Maker liquidations first remove liquidity. If residual perp exposure remains, the maker converts into a taker
/// position with taker margin ratios. That resulting taker position may be liquidatable immediately.
///
/// @dev BAD DEBT
/// Bad debt occurs when a position is closed with negative equity. The insurance fund is used first. If insurance is
/// insufficient, the remainder is recorded as outstanding bad debt.
///
/// While outstanding bad debt exists, outgoing margin payouts and fee withdrawals are socialized by charging a
/// recapitalization amount against payouts. Insurance inflows are routed to repay outstanding bad debt before rebuilding
/// the insurance fund.
///
/// @dev PRICE IMPACT
/// Because pricing relies on an AMM, large swaps can manipulate prices, especially in low-liquidity markets. The
/// PriceImpact module returns dynamic sqrt-price bounds for a proposed swap. Trades that would move the AMM outside
/// those bounds revert.
contract Perp is IUnlockCallback, ERC721, Ownable {
    using SafeCastLib for *;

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
    uint256 public nextPosId;
    uint256 public protocolFee;
    uint256 public timelock;
    Modules public modules;
    mapping(bytes => uint256) public executableAt;
    mapping(bytes4 => bool) public abdicated;

    constructor(
        IProtocolFeeManager protocolFeeManager,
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
        protocolFee = protocolFeeManager.protocolFee();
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
        s.rates.lastTouch = block.timestamp.toUint40();
        nextPosId = 1;
    }

    function name() public view override returns (string memory) {
        return name_;
    }

    function symbol() public view override returns (string memory) {
        return symbol_;
    }

    function tokenURI(uint256) public view override returns (string memory) {
        return tokenUri_;
    }

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, HOOKS);
    }

    function positions(uint256 posId)
        external
        view
        returns (
            Delta delta,
            uint128 margin,
            uint24 liqMarginRatio,
            uint24 backstopMarginRatio,
            int256 lastCumlFundingX96
        )
    {
        Position storage pos = s.positions[posId];
        return (pos.delta, pos.margin, pos.liqMarginRatio, pos.backstopMarginRatio, pos.lastCumlFundingX96);
    }

    function makerDetails(uint256 posId)
        external
        view
        returns (
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 lastLongUtilEarningsX96,
            uint256 lastShortUtilEarningsX96,
            Capacity memory capacity_,
            MakerFunding memory lastCumlFunding
        )
    {
        Maker storage maker = s.makers[posId];
        return (
            maker.tickLower,
            maker.tickUpper,
            maker.liquidity,
            maker.lastLongUtilEarningsX96,
            maker.lastShortUtilEarningsX96,
            maker.capacity,
            maker.lastCumlFunding
        );
    }

    function takerDetails(uint256 posId)
        external
        view
        returns (uint256 lastLongUtilPaymentsX96, uint256 lastShortUtilPaymentsX96)
    {
        Taker storage taker = s.takers[posId];
        return (taker.lastLongUtilPaymentsX96, taker.lastShortUtilPaymentsX96);
    }

    function feeFund() external view returns (uint80 insurance, uint80 creatorFees, uint80 protocolFees) {
        return (s.feeFund.insurance, s.feeFund.creatorFees, s.feeFund.protocolFees);
    }

    function solvencyState() external view returns (uint128 badDebt, uint128 totalMargin) {
        return (s.solvencyState.badDebt, s.solvencyState.totalMargin);
    }

    function openInterest() external view returns (uint128 long, uint128 short) {
        return (s.oi.long, s.oi.short);
    }

    function capacity() external view returns (uint128 long, uint128 short) {
        return (s.cap.long, s.cap.short);
    }

    function rates()
        external
        view
        returns (int88 fundingPerDay, uint64 longUtilFeePerDay, uint64 shortUtilFeePerDay, uint40 lastTouch)
    {
        return (s.rates.fundingPerDay, s.rates.longUtilFeePerDay, s.rates.shortUtilFeePerDay, s.rates.lastTouch);
    }

    function emas() external view returns (uint128 ammPrice, uint128 index) {
        return (s.emas.ammPrice, s.emas.index);
    }

    function cumulatives()
        external
        view
        returns (
            int256 fundingX96,
            int256 fundingDivSqrtPX96,
            uint256 longUtilPaymentsX96,
            uint256 shortUtilPaymentsX96,
            uint256 longUtilEarningsX96,
            uint256 shortUtilEarningsX96
        )
    {
        return (
            s.cumls.fundingX96,
            s.cumls.fundingDivSqrtPX96,
            s.cumls.longUtilPaymentsX96,
            s.cumls.shortUtilPaymentsX96,
            s.cumls.longUtilEarningsX96,
            s.cumls.shortUtilEarningsX96
        );
    }

    function poolState()
        external
        view
        returns (int24 tick, uint160 sqrtPriceX96, uint256 ammPriceX96, uint128 liquidity)
    {
        (sqrtPriceX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        ammPriceX96 = FixedPointMathLib.fullMulDivN(sqrtPriceX96, sqrtPriceX96, Q96_RES);
        liquidity = StateLibrary.getLiquidity(POOL_MANAGER, POOL_ID);
    }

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

    function setTimelock(uint256 newTimelock) external {
        _consumeTimelock();
        timelock = newTimelock;
        emit SetTimelock(newTimelock);
    }

    function abdicate(bytes4 selector) external {
        _consumeTimelock();
        abdicated[selector] = true;
        emit Abdicate(selector);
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

    function donate(uint128 amount) external {
        PerpLogic.donate(s, amount);
    }

    function touch() external {
        PerpLogic.touch(s, env());
    }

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

        if (currency0Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_0.toId(), currency0Delta.toUint256());
        else if (currency0Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_0.toId(), (-currency0Delta).toUint256());

        if (currency1Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_1.toId(), currency1Delta.toUint256());
        else if (currency1Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_1.toId(), (-currency1Delta).toUint256());

        return action == MODIFY_LIQUIDITY ? abi.encode(balanceDelta, feeDelta) : abi.encode(balanceDelta);
    }

    function env() internal view returns (Env memory) {
        return Env({modules: modules, poolId: POOL_ID, emaWindow: EMA_WINDOW, protocolFee: protocolFee});
    }

    function _consumeTimelock() internal {
        if (executableAt[msg.data] == 0) revert DataNotTimelocked();
        if (block.timestamp < executableAt[msg.data]) revert TimelockNotExpired();
        if (abdicated[msg.sig]) revert Abdicated();

        executableAt[msg.data] = 0;
        emit Accept(msg.sig, msg.data);
    }
}
