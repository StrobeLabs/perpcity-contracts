// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Errors.sol";
import "./libraries/Constants.sol";
import "./libraries/SharedStructs.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {LibString} from "@solady/src/utils/LibString.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

contract Perp is IUnlockCallback, ERC721, Ownable {
    using SafeCastLib for *;

    IProtocolFeeManager internal immutable PROTOCOL_FEE_MANAGER;

    uint256 public immutable EMA_WINDOW;
    PoolId public immutable POOL_ID;
    Currency internal immutable CURRENCY_0;
    Currency internal immutable CURRENCY_1;

    bytes32 internal immutable NAME;
    bytes32 internal immutable SYMBOL;
    bytes32 internal immutable TOKEN_URI;

    PerpStorage internal s;
    uint256 internal nextPosId;
    uint256 internal protocolFee;
    Modules public modules;

    constructor(
        IProtocolFeeManager protocolFeeManager,
        address owner,
        bytes32 _name,
        bytes32 _symbol,
        bytes32 _tokenUri,
        Modules memory _modules,
        PoolKey memory _poolKey,
        uint24 emaWindow,
        uint128 index
    ) {
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        protocolFee = protocolFeeManager.protocolFee();
        _initializeOwner(owner);

        NAME = _name;
        SYMBOL = _symbol;
        TOKEN_URI = _tokenUri;

        modules = _modules;
        POOL_ID = _poolKey.toId();
        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);

        EMA_WINDOW = emaWindow;
        s.emas = PricePair({ammPrice: index, index: index});
        s.rates.lastTouch = block.timestamp.toUint40();
        nextPosId = 1;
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

    function syncProtocolFee() external {
        protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();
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
        bool burn = PerpLogic.adjustMaker(s, env(), params);
        if (burn) _burn(params.posId);
    }

    function liquidateMaker(uint256 posId, address liquidationFeeRecipient) external {
        if (!_exists(posId)) revert PositionDoesNotExist();
        bool burn = PerpLogic.liquidateMaker(s, env(), posId, ownerOf(posId), liquidationFeeRecipient);
        if (burn) _burn(posId);
    }

    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        PerpLogic.backstopMaker(s, env(), posId, marginIn);
        _transfer(ownerOf(posId), positionRecipient, posId);
    }

    function openTaker(OpenTakerParams calldata params) external returns (uint256 posId) {
        posId = nextPosId++;
        _mint(params.holder, posId);
        PerpLogic.openTaker(s, env(), posId, params);
    }

    function adjustTaker(AdjustTakerParams calldata params) external {
        if (!_isApprovedOrOwner(msg.sender, params.posId)) revert UnauthorizedCaller();
        bool burn = PerpLogic.adjustTaker(s, env(), params);
        if (burn) _burn(params.posId);
    }

    function liquidateTaker(uint256 posId, address liquidationFeeRecipient) external {
        if (!_exists(posId)) revert PositionDoesNotExist();
        PerpLogic.liquidateTaker(s, env(), posId, ownerOf(posId), liquidationFeeRecipient);
        _burn(posId);
    }

    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        if (!_exists(posId)) revert PositionDoesNotExist();
        PerpLogic.backstopTaker(s, env(), posId, marginIn);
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
}
