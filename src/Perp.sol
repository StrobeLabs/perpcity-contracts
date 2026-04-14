// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Constants.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {LibString} from "@solady/src/utils/LibString.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";

contract Perp is IPerp, IUnlockCallback, ERC721, Ownable {
    using SafeCastLib for *;

    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    uint256 public immutable EMA_WINDOW;
    PoolId public immutable POOL_ID;
    Currency private immutable CURRENCY_0;
    Currency private immutable CURRENCY_1;

    bytes32 public immutable NAME;
    bytes32 public immutable SYMBOL;
    bytes32 public immutable TOKEN_URI;

    PerpLogic.PerpStorage internal s;

    constructor(
        IProtocolFeeManager protocolFeeManager,
        Modules memory _modules,
        uint24 emaWindow,
        address owner,
        bytes32 _name,
        bytes32 _symbol,
        bytes32 _tokenUri,
        uint128 index,
        PoolKey memory _poolKey
    ) {
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        EMA_WINDOW = emaWindow;
        _initializeOwner(owner);
        NAME = _name;
        SYMBOL = _symbol;
        TOKEN_URI = _tokenUri;

        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        POOL_ID = _poolKey.toId();

        s.protocolFee = protocolFeeManager.protocolFee();
        s.modules = _modules;
        s.nextPosId = 1;
        s.emas = PricePair({ammPrice: index, index: index});
        s.rates.lastTouch = block.timestamp.toUint40();
    }

    function name() public view override returns (string memory) {
        return LibString.fromSmallString(NAME);
    }

    function symbol() public view override returns (string memory) {
        return LibString.fromSmallString(SYMBOL);
    }

    function tokenURI(uint256) public view override returns (string memory) {
        return LibString.fromSmallString(TOKEN_URI);
    }

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, NULL_HOOKS);
    }

    function modules() external view returns (IBeacon, IFees, IFunding, IMarginRatios, IPriceImpact, IPricing) {
        Modules storage m = s.modules;
        return (m.beacon, m.fees, m.funding, m.marginRatios, m.priceImpact, m.pricing);
    }

    function positions(uint256 posId) external view returns (Delta, uint128, uint24, uint24, int256) {
        Position storage pos = s.positions[posId];
        return (pos.delta, pos.margin, pos.liqMarginRatio, pos.backstopMarginRatio, pos.lastCumlFundingX96);
    }

    function makerDetails(uint256 posId)
        external
        view
        returns (int24, int24, uint128, uint256, uint256, Capacity memory, MakerFunding memory)
    {
        MakerDetails storage maker = s.makerDetails[posId];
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

    function takerDetails(uint256 posId) external view returns (uint256, uint256) {
        TakerDetails storage taker = s.takerDetails[posId];
        return (taker.lastLongUtilPaymentsX96, taker.lastShortUtilPaymentsX96);
    }

    function feeFund() external view returns (uint80, uint80, uint80) {
        FeeFund storage fund = s.feeFund;
        return (fund.insurance, fund.creatorFees, fund.protocolFees);
    }

    function solvencyState() external view returns (uint128, uint128) {
        SolvencyState storage solvency = s.solvencyState;
        return (solvency.badDebt, solvency.totalMargin);
    }

    function openInterest() external view returns (uint128, uint128) {
        OpenInterest storage oi = s.openInterest;
        return (oi.long, oi.short);
    }

    function capacity() external view returns (uint128, uint128) {
        Capacity storage cap = s.capacity;
        return (cap.long, cap.short);
    }

    function emas() external view returns (uint128, uint128) {
        PricePair storage pair = s.emas;
        return (pair.ammPrice, pair.index);
    }

    function cumulatives() external view returns (int256, int256, uint256, uint256, uint256, uint256) {
        Cumulatives storage c = s.cumulatives;
        return (
            c.fundingX96,
            c.fundingDivSqrtPX96,
            c.longUtilPaymentsX96,
            c.shortUtilPaymentsX96,
            c.longUtilEarningsX96,
            c.shortUtilEarningsX96
        );
    }

    function rates() external view returns (int88, uint64, uint64, uint40) {
        Rates storage r = s.rates;
        return (r.fundingPerDay, r.longUtilFeePerDay, r.shortUtilFeePerDay, r.lastTouch);
    }

    function ticks(int24 tick) external view returns (int256, int256) {
        TickInfo storage info = s.ticks[tick];
        return (info.cumlFundingOppX96, info.cumlFundingDivSqrtPOppX96);
    }

    function collectCreatorFees(address recipient) external onlyOwner {
        uint80 creatorFees = s.feeFund.creatorFees;
        SafeTransferLib.safeTransfer(USDC, recipient, creatorFees);
        s.feeFund.creatorFees = 0;
    }

    function collectProtocolFees(address recipient) external {
        if (!PROTOCOL_FEE_MANAGER.canCollectProtocolFees(msg.sender)) revert UnauthorizedCaller();
        uint80 protocolFees = s.feeFund.protocolFees;
        SafeTransferLib.safeTransfer(USDC, recipient, protocolFees);
        s.feeFund.protocolFees = 0;
    }

    function donate(uint128 amount) external {
        PerpLogic.donate(s, amount);
    }

    function touch() external {
        PerpLogic.touch(s, _env());
    }

    function syncProtocolFee() external {
        PerpLogic.syncProtocolFee(s, _env());
    }

    function openMaker(
        address holder,
        uint128 margin,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint256 maxAmt0In,
        uint256 maxAmt1In
    ) external returns (uint256 posId) {
        return PerpLogic.openMaker(s, _env(), holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In);
    }

    function adjustMaker(uint256 posId, int128 marginDelta, int128 liquidityDelta, uint256 amt0Limit, uint256 amt1Limit)
        external
    {
        PerpLogic.adjustMaker(s, _env(), posId, marginDelta, liquidityDelta, amt0Limit, amt1Limit);
    }

    function liquidateMaker(uint256 posId, address liquidationFeeRecipient) external {
        PerpLogic.liquidateMaker(s, _env(), posId, liquidationFeeRecipient);
    }

    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        PerpLogic.backstopMaker(s, _env(), posId, marginIn, positionRecipient);
    }

    function openTaker(address holder, uint128 margin, int256 perpDelta, uint256 amt1Limit)
        external
        returns (uint256 posId)
    {
        return PerpLogic.openTaker(s, _env(), holder, margin, perpDelta, amt1Limit);
    }

    function adjustTaker(uint256 posId, int128 marginDelta, int256 perpDelta, uint256 amt1Limit) external {
        PerpLogic.adjustTaker(s, _env(), posId, marginDelta, perpDelta, amt1Limit);
    }

    function liquidateTaker(uint256 posId, address liquidationFeeRecipient) external {
        PerpLogic.liquidateTaker(s, _env(), posId, liquidationFeeRecipient);
    }

    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        PerpLogic.backstopTaker(s, _env(), posId, marginIn, positionRecipient);
    }

    function perpCheckApprovedOrOwner(address operator, uint256 posId) external view returns (bool) {
        _checkSelfCall();
        return _isApprovedOrOwner(operator, posId);
    }

    function perpExists(uint256 posId) external view returns (bool) {
        _checkSelfCall();
        return _exists(posId);
    }

    function perpMintPosition(address holder) external returns (uint256 posId) {
        _checkSelfCall();
        posId = s.nextPosId++;
        _mint(holder, posId);
    }

    function perpBurnPosition(uint256 posId) external {
        _checkSelfCall();
        _burn(posId);
    }

    function perpTransferPosition(address from, address to, uint256 posId) external {
        _checkSelfCall();
        _transfer(from, to, posId);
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

    function _env() internal view returns (PerpLogic.Env memory env) {
        env = PerpLogic.Env({
            protocolFeeManager: PROTOCOL_FEE_MANAGER,
            emaWindow: EMA_WINDOW,
            poolId: POOL_ID,
            currency0: CURRENCY_0,
            currency1: CURRENCY_1
        });
    }

    function _checkSelfCall() internal view {
        if (msg.sender != address(this)) revert UnauthorizedCaller();
    }
}
