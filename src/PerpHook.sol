// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { AccountingToken } from "./AccountingToken.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "v4-periphery/src/interfaces/IPositionManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { UniversalRouter } from "@uniswap/universal-router/contracts/UniversalRouter.sol";
import { Commands } from "@uniswap/universal-router/contracts/libraries/Commands.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IBeacon } from "./interfaces/IBeacon.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";

// TODO: organize import order
// TODO: remove unused imports
// TODO: organize state variable order
// TODO: less arbitrary starting accounting token supply
// TODO: use ERC-6909 for accounting tokens
// TODO: correct typing for structs, params (for safety), and global variables / constants
//      - uint128 for margin and leverage
//      - uint24 for fee
//      - int24 for tickSpacing
//      - uint128 for margin
//      - uint128 for leverage
// TODO: less arbitrary deadline for ROUTER.execute
// TODO: check for rounding errors due to setting token supply to max uint256
// TODO: see if there's a way to keep poolKey immutable
// TODO: check if there's something better to put than 0 for minAmountOut in _swapExactInputSingle() in
// openTakerPosition()
// TODO: ensure reversing SETTLE and TAKE for exact out is correct
// TODO: replace any requires left with custom errors
// TODO: reorder structs for packing
// TODO: check for rounding errors
// TODO: check uint218 castings for safety (maybe use uniswap safe casting library)
// TODO: maybe check currency1 balance before and after position mint and pull that instead of margin
// TODO: maybe use uniswap math for funding rate etc. instead of custom math with PRECISION (maybe use prb-math)
// TODO: more sensible function ordering
// TODO: solutoin for markPrice() visibility to make call cheaper in _updateFundingRate() but still allow external queries
// TODO: use TWAPS for funding (uniswap price oracle, think of solution for index)
// TODO: simplify int256 and uint256 mixing / casting for funding related variables
// TODO: liquidation related functions visibility (external when possible instead of public)
// TODO: incorporate for fees in token0 (maybe add to maker position size or convert to token1 fee)
// TODO: using mark for liquidation can cause cascading liquidations, using index can make bad debt more likely

contract PerpHook {
    using StateLibrary for IPoolManager;

    // get liquidity, lower, & upper from position manager
    struct MakerPosition {
        address holder;
        uint256 perpsBorrowed;
        int256 entryCumulativeFunding;
        int256 entryCumulativeFundingDivBySqrtMark;
    }

    struct TakerPosition {
        address holder;
        bool isLong;
        uint128 size;
        uint256 margin;
        uint256 entryValue;
        int256 entryCumulativeFunding;
    }

    IERC20 private immutable USDC;

    IPoolManager private immutable POOL_MANAGER;
    IPositionManager private immutable POSITION_MANAGER;
    UniversalRouter private immutable ROUTER;
    IPermit2 private immutable PERMIT2;

    PoolKey private poolKey;

    uint256 private immutable MIN_MARGIN;
    uint256 private immutable MAX_MARGIN;
    uint256 private immutable MIN_OPENING_LEVERAGE;
    uint256 private immutable MAX_OPENING_LEVERAGE;

    IBeacon private immutable beacon;

    uint256 private constant PRECISION = 1e18;

    uint256 private nextTakerPosId;
    mapping(uint256 takerPosId => TakerPosition takerPos) private takerPositions;
    mapping(uint256 makerPosId => MakerPosition makerPos) private makerPositions;
    int256 private fundingRate;
    int256 private cumulativeFunding;
    int256 private cumulativeFundingDivBySqrtMark;
    uint256 private lastFundingUpdate;
    
    error MarginTooLow(uint256 desiredMargin, uint256 minMargin);
    error MarginTooHigh(uint256 desiredMargin, uint256 maxMargin);
    error LeverageTooLow(uint256 desiredLeverage, uint256 minOpeningLeverage);
    error LeverageTooHigh(uint256 desiredLeverage, uint256 maxOpeningLeverage);
    error NotPositionHolder(address caller, address positionHolder);
    constructor(
        address usdc,
        uint24 lpFee,
        int24 tickSpacing,
        address poolManager,
        address positionManager,
        address router,
        address permit2,
        uint256 minMargin,
        uint256 maxMargin,
        uint256 minOpeningLeverage,
        uint256 maxOpeningLeverage,
        uint160 startingPrice
    ) {
        USDC = IERC20(usdc);

        POOL_MANAGER = IPoolManager(poolManager);
        POSITION_MANAGER = IPositionManager(positionManager);
        ROUTER = UniversalRouter(payable(router));
        PERMIT2 = IPermit2(permit2);

        MIN_MARGIN = minMargin;
        MAX_MARGIN = maxMargin;
        MIN_OPENING_LEVERAGE = minOpeningLeverage;
        MAX_OPENING_LEVERAGE = maxOpeningLeverage;

        AccountingToken perpAccounting = new AccountingToken("Perp Accounting Token", "PERP", type(uint256).max);
        AccountingToken usdAccounting = new AccountingToken("USD Accounting Token", "USD", type(uint256).max);

        _approveTokenWithPermit2(address(perpAccounting), type(uint160).max, type(uint48).max);
        _approveTokenWithPermit2(address(usdAccounting), type(uint160).max, type(uint48).max);

        poolKey = PoolKey({
            currency0: Currency.wrap(address(perpAccounting)),
            currency1: Currency.wrap(address(usdAccounting)),
            fee: lpFee,
            tickSpacing: tickSpacing,
            hooks: IHooks(address(this))
        });
        // startingPrice expressed as floor(sqrt(token1 / token0) * 2^96)
        POOL_MANAGER.initialize(poolKey, startingPrice);
    }

    function openMakerPosition(uint128 margin, int24 tickLower, int24 tickUpper) external { 
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(tickUpper);

        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(
            sqrtPriceLower,
            sqrtPriceUpper,
            margin
        );

        (uint256 tokenId, uint256 perpsBorrowed) = _mintLiquidityPosition(tickLower, tickUpper, liquidity, type(uint128).max, margin);

        _updateCumulativeFunding();
        _updateFundingRate();

        makerPositions[tokenId] = MakerPosition({
            holder: msg.sender,
            perpsBorrowed: perpsBorrowed,
            entryCumulativeFunding: cumulativeFunding,
            entryCumulativeFundingDivBySqrtMark: cumulativeFundingDivBySqrtMark
        });

        USDC.transferFrom(msg.sender, address(this), margin);
    }

    function closeMakerPosition(uint256 makerPosId) external { 
        if (isMakerLiquidatable(makerPosId)) {
            liquidateMaker(makerPosId);
            return;
        }

        if (makerPositions[makerPosId].holder != msg.sender) revert NotPositionHolder(msg.sender, makerPositions[makerPosId].holder);

        (uint256 perpsReceived, uint256 usdReceived) = _burnLiquidityPosition(makerPosId);

        _updateCumulativeFunding();
        _updateFundingRate();

        if (perpsReceived > makerPositions[makerPosId].perpsBorrowed) {
            usdReceived += _swapExactInputSingle(true, SafeCast.toUint128(perpsReceived - makerPositions[makerPosId].perpsBorrowed), 0);
        }else {
            usdReceived -= _swapExactOutputSingle(false, SafeCast.toUint128(makerPositions[makerPosId].perpsBorrowed - perpsReceived), type(uint128).max);
        }

        // calculate funding
        // subtract funding
        int256 funding = 0;

        USDC.transfer(msg.sender, uint256(int256(usdReceived) + funding));

        delete makerPositions[makerPosId];
    }

    function liquidateMaker(uint256 makerPosId) public { }

    function isMakerLiquidatable(uint256 makerPosId) public view returns (bool) {
        
    }

    function openTakerPosition(bool isLong, uint128 margin, uint128 leverage) external {
        if (margin < MIN_MARGIN) revert MarginTooLow(margin, MIN_MARGIN);
        if (margin > MAX_MARGIN) revert MarginTooHigh(margin, MAX_MARGIN);
        if (leverage < MIN_OPENING_LEVERAGE) revert LeverageTooLow(leverage, MIN_OPENING_LEVERAGE);
        if (leverage > MAX_OPENING_LEVERAGE) revert LeverageTooHigh(leverage, MAX_OPENING_LEVERAGE);

        uint128 perpsMoved;
        if (isLong) {
            uint128 amountIn = margin * leverage; // usd moved in
            perpsMoved = _swapExactInputSingle(false, amountIn, 0); // perps moved out
        } else {
            uint128 amountOut = margin * leverage; // usd moved out
            perpsMoved = _swapExactOutputSingle(true, amountOut, type(uint128).max); // perps moved in
        }

        _updateCumulativeFunding();
        _updateFundingRate();

        takerPositions[nextTakerPosId] = TakerPosition({
            holder: msg.sender,
            isLong: isLong,
            size: perpsMoved,
            margin: margin,
            entryValue: margin * leverage,
            entryCumulativeFunding: cumulativeFunding
        });
        nextTakerPosId++;

        USDC.transferFrom(msg.sender, address(this), margin);
    }

    function closeTakerPosition(uint256 takerPosId) external { 
        if (isTakerLiquidatable(takerPosId)) {
            liquidateTaker(takerPosId);
            return;
        }

        if (takerPositions[takerPosId].holder != msg.sender) revert NotPositionHolder(msg.sender, takerPositions[takerPosId].holder);

        uint256 notionalValue;
        int256 pnl;
        if (takerPositions[takerPosId].isLong) {
            notionalValue = _swapExactInputSingle(false, takerPositions[takerPosId].size, 0);
            pnl = int256(notionalValue) - int256(takerPositions[takerPosId].entryValue);
        } else {
            notionalValue = _swapExactOutputSingle(true, takerPositions[takerPosId].size, type(uint128).max);
            pnl = int256(takerPositions[takerPosId].entryValue) - int256(notionalValue);
        }

        _updateCumulativeFunding();
        _updateFundingRate();

        int256 funding = (takerPositions[takerPosId].entryCumulativeFunding - cumulativeFunding) * SafeCast.toInt256(takerPositions[takerPosId].size);
        if (takerPositions[takerPosId].isLong) funding = -funding;

        USDC.transfer(msg.sender, uint256(int256(takerPositions[takerPosId].margin) + pnl + funding));

        delete takerPositions[takerPosId];
    }

    function liquidateTaker(uint256 takerPosId) public { }

    function isTakerLiquidatable(uint256 takerPosId) public view returns (bool) {
        
    }

    function _approveTokenWithPermit2(address token, uint160 amount, uint48 expiration) internal {
        IERC20(token).approve(address(PERMIT2), type(uint256).max);
        PERMIT2.approve(token, address(ROUTER), amount, expiration);
    }

    function _swapExactInputSingle(
        bool zeroForOne,
        uint128 amountIn,
        uint128 minAmountOut
    )
        internal
        returns (uint128 amountOut)
    {
        // Encode the Universal Router command
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);

        // Encode V4Router actions
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));

        // Prepare parameters for each action
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: poolKey,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minAmountOut,
                hookData: bytes("")
            })
        );

        // Get input and output currencies based on swap direction
        Currency inputCurrency = zeroForOne ? poolKey.currency0 : poolKey.currency1;
        Currency outputCurrency = zeroForOne ? poolKey.currency1 : poolKey.currency0;

        // Encode settle and take parameters
        params[1] = abi.encode(inputCurrency, amountIn);
        params[2] = abi.encode(outputCurrency, minAmountOut);

        // Combine actions and params into inputs
        inputs[0] = abi.encode(actions, params);

        // Get balance of output currency before swap, used to calculate amountOut
        uint256 outputCurrencyBalanceBefore = outputCurrency.balanceOfSelf();

        // Execute the swap
        uint256 deadline = block.timestamp + 20;
        ROUTER.execute(commands, inputs, deadline);

        // Verify and return the output amount
        uint256 outputCurrencyBalanceAfter = outputCurrency.balanceOfSelf();
        amountOut = SafeCast.toUint128(outputCurrencyBalanceAfter - outputCurrencyBalanceBefore);
        require(amountOut >= minAmountOut, "Under min output amount");
    }

    function _swapExactOutputSingle(
        bool zeroForOne,
        uint128 amountOut,
        uint128 maxAmountIn
    )
        internal
        returns (uint128 amountIn)
    {
        // Encode the Universal Router command
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);

        // Encode V4Router actions
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_OUT_SINGLE), uint8(Actions.TAKE_ALL), uint8(Actions.SETTLE_ALL));

        // Prepare parameters for each action
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactOutputSingleParams({
                poolKey: poolKey,
                zeroForOne: zeroForOne,
                amountOut: amountOut,
                amountInMaximum: maxAmountIn,
                hookData: bytes("")
            })
        );

        // Get input and output currencies based on swap direction
        Currency inputCurrency = zeroForOne ? poolKey.currency0 : poolKey.currency1;
        Currency outputCurrency = zeroForOne ? poolKey.currency1 : poolKey.currency0;

        // Encode settle and take parameters
        params[1] = abi.encode(outputCurrency, amountOut);
        params[2] = abi.encode(inputCurrency, maxAmountIn);

        // Combine actions and params into inputs
        inputs[0] = abi.encode(actions, params);

        // Get balance of output currency before swap, used to calculate amountOut
        uint256 inputCurrencyBalanceBefore = inputCurrency.balanceOfSelf();

        // Execute the swap
        uint256 deadline = block.timestamp + 20;
        ROUTER.execute(commands, inputs, deadline);

        // Verify and return the output amount
        uint256 inputCurrencyBalanceAfter = inputCurrency.balanceOfSelf();
        amountIn = SafeCast.toUint128(inputCurrencyBalanceBefore - inputCurrencyBalanceAfter);
        require(amountIn <= maxAmountIn, "Over max input amount");
    }

    function _mintLiquidityPosition(int24 tickLower, int24 tickUpper, uint256 liquidity, uint128 amount0Max, uint128 amount1Max) internal returns (uint256 tokenId, uint256 amount0In) {
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));

        bytes[] memory params = new bytes[](2); // new bytes[](3) for ETH liquidity positions

        params[0] = abi.encode(poolKey, tickLower, tickUpper, liquidity, amount0Max, amount1Max, address(this), bytes(""));
        params[1] = abi.encode(poolKey.currency0, poolKey.currency1);

        tokenId = POSITION_MANAGER.nextTokenId();

        uint256 amount0BalanceBefore = poolKey.currency0.balanceOfSelf();

        uint256 deadline = block.timestamp + 20;
        POSITION_MANAGER.modifyLiquidities{value: 0}(
            abi.encode(actions, params),
            deadline
        );

        uint256 amount0BalanceAfter = poolKey.currency0.balanceOfSelf();
        amount0In = amount0BalanceBefore - amount0BalanceAfter;
    }

    function _burnLiquidityPosition(uint256 tokenId) internal returns (uint256 amount0Out, uint256 amount1Out) {
        bytes memory actions = abi.encodePacked(Actions.BURN_POSITION);

        bytes[] memory params = new bytes[](1);
        params[0] = abi.encode(tokenId, 0, 0, bytes(""));

        uint256 amount0BalanceBefore = poolKey.currency0.balanceOfSelf();
        uint256 amount1BalanceBefore = poolKey.currency1.balanceOfSelf();

        uint256 deadline = block.timestamp + 60;
        POSITION_MANAGER.modifyLiquidities(
            abi.encode(actions, params),
            deadline
        );

        uint256 amount0BalanceAfter = poolKey.currency0.balanceOfSelf();
        uint256 amount1BalanceAfter = poolKey.currency1.balanceOfSelf();
        amount0Out = amount0BalanceAfter - amount0BalanceBefore;
        amount1Out = amount1BalanceAfter - amount1BalanceBefore;
    }

    function _updateCumulativeFunding() internal {
        uint256 timeSinceLastUpdate = block.timestamp - lastFundingUpdate;
        // funding owed per second * time since last update (in seconds); PRECISION cancels out fundingRate PRECISION
        cumulativeFunding += fundingRate * int256(timeSinceLastUpdate) / int256(PRECISION);

        (uint160 sqrtPriceX96, , , ) = POOL_MANAGER.getSlot0(poolKey.toId());
        cumulativeFundingDivBySqrtMark += fundingRate * int256(timeSinceLastUpdate) / int256(uint256(sqrtPriceX96)) / int256(PRECISION);

        lastFundingUpdate = block.timestamp;
    }

    function _updateFundingRate() internal {
        (uint160 sqrtPriceX96, , , ) = POOL_MANAGER.getSlot0(poolKey.toId());
        uint256 markPrice = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 2 ** 192);

        (uint256 indexPrice, ) = beacon.getData();

        // a notional size 1 long position would pay (markPrice - indexPrice) over the next 1 day
        fundingRate = (int256(markPrice) - int256(indexPrice)) * int256(PRECISION) / 1 days;
    }
}
