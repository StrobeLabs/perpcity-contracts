// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

// openzeppelin imports
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// uniswap v4 core imports
import { Hooks, IHooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { SwapParams, ModifyLiquidityParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { SafeCast } from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

// uniswap v4 periphery imports
import { BaseHook } from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import { IMsgSender } from "@uniswap/v4-periphery/src/interfaces/IMsgSender.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

// uniswap v4 universal router imports
import { IUniversalRouter } from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";

// permit2 imports
import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";

// internal imports
import { Tick } from "./libraries/Tick.sol";
import { Perp } from "./libraries/Perp.sol";
import { AccountingToken } from "./AccountingToken.sol";
import { UniswapV4Utility } from "./libraries/UniswapV4Utility.sol";
import { TokenMath } from "./libraries/TokenMath.sol";
import { Positions } from "./libraries/Positions.sol";
import { FixedPoint96 } from "./libraries/FixedPoint96.sol";
import { Funding } from "./libraries/Funding.sol";
import { MoreSignedMath } from "./libraries/MoreSignedMath.sol";

contract PerpHook is BaseHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using Perp for Perp.MarginBounds;
    using Perp for Perp.LeverageBounds;
    using Perp for Perp.Info;
    using TokenMath for uint128;
    using TokenMath for uint256;
    using SafeCast for uint256;
    using SafeCast for uint128;
    using SafeCast for int128;
    using Tick for mapping(int24 => Tick.GrowthInfo);

    mapping(PoolId => Perp.Info) public perps;

    IUniversalRouter public immutable router;
    IPositionManager public immutable positionManager;
    IPermit2 public immutable permit2;
    IERC20 public immutable usdc;

    error InvalidCaller(address caller, address expectedCaller);
    error InvalidClose(address caller, address holder, bool isLiquidated);

    constructor(
        IPoolManager _poolManager,
        IUniversalRouter _router,
        IPositionManager _positionManager,
        IPermit2 _permit2,
        IERC20 _usdc
    )
        BaseHook(_poolManager)
    {
        router = _router;
        positionManager = _positionManager;
        permit2 = _permit2;
        usdc = _usdc;
    }

    function createPerp(
        address beacon,
        uint24 tradingFee,
        uint128 minMargin,
        uint128 maxMargin,
        uint128 minOpeningLeverageX96,
        uint128 maxOpeningLeverageX96,
        uint128 liquidationMarginRatioX96,
        uint128 liquidationFeeX96,
        uint128 liquidationFeeSplitX96,
        int128 fundingInterval,
        int24 tickSpacing,
        uint160 startingSqrtPriceX96
    )
        external
        returns (PoolId perpId)
    {
        IERC20 currency0 = new AccountingToken(type(uint128).max);
        IERC20 currency1 = new AccountingToken(type(uint128).max);

        UniswapV4Utility.approveRouterAndPositionManager(
            permit2, address(router), address(positionManager), currency0, currency1
        );

        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(address(currency0)),
            currency1: Currency.wrap(address(currency1)),
            fee: 0,
            tickSpacing: tickSpacing,
            hooks: IHooks(address(this))
        });
        perpId = poolKey.toId();

        poolManager.initialize(poolKey, startingSqrtPriceX96);

        Perp.MarginBounds memory marginBounds =
            Perp.MarginBounds({ minOpeningMargin: minMargin, maxOpeningMargin: maxMargin });

        Perp.LeverageBounds memory leverageBounds = Perp.LeverageBounds({
            minOpeningLeverageX96: minOpeningLeverageX96,
            maxOpeningLeverageX96: maxOpeningLeverageX96,
            liquidationLeverageX96: liquidationMarginRatioX96
        });

        Perp.Info storage perp = perps[perpId];

        perp.poolKey = poolKey;
        perp.beacon = beacon;
        perp.tradingFee = tradingFee;
        perp.marginBounds = marginBounds;
        perp.leverageBounds = leverageBounds;
        perp.liquidationFeeX96 = liquidationFeeX96;
        perp.liquidationFeeSplitX96 = liquidationFeeSplitX96;
        perp.fundingInterval = fundingInterval;
    }

    // ------------
    // PERP ACTIONS
    // ------------

    function openMakerPosition(
        PoolId perpId,
        uint128 margin,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper
    )
        external
        returns (uint256 makerPosId)
    {
        Perp.Info storage perp = perps[perpId];

        perp.marginBounds.validateOpeningMargin(margin);

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(perpId);
        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        uint256 notional = Perp.calculateMakerNotional(sqrtPriceX96, sqrtPriceLowerX96, sqrtPriceUpperX96, liquidity);
        uint256 leverageX96 = FullMath.mulDiv(FixedPoint96.UINT_Q96, notional, margin.scale6To18());
        perp.leverageBounds.validateOpeningLeverage(leverageX96);

        uint256 perpsBorrowed;
        uint256 usdBorrowed;
        (makerPosId, perpsBorrowed, usdBorrowed) = UniswapV4Utility.mintLiquidityPosition(
            perp.poolKey, positionManager, tickLower, tickUpper, liquidity, type(uint128).max, type(uint128).max
        );

        perp.makerPositions[makerPosId] = Positions.MakerInfo({
            holder: msg.sender,
            margin: margin,
            liquidity: liquidity,
            tickLower: tickLower,
            tickUpper: tickUpper,
            sqrtPriceLowerX96: sqrtPriceLowerX96,
            sqrtPriceUpperX96: sqrtPriceUpperX96,
            perpsBorrowed: perpsBorrowed.toUint128(),
            usdBorrowed: usdBorrowed.toUint128(),
            entryTwPremiumX96: perp.twPremiumX96,
            entryTwPremiumDivBySqrtMarkX96: perp.twPremiumDivBySqrtMarkX96
        });

        usdc.transferFrom(msg.sender, address(this), margin);
    }

    function closeMakerPosition(PoolId perpId, uint256 makerPosId) external {
        Perp.Info storage perp = perps[perpId];
        Positions.MakerInfo memory makerPos = perp.makerPositions[makerPosId];
        PoolKey memory poolKey = perp.poolKey;

        (uint256 perpsReceived, uint256 usdReceived) =
            UniswapV4Utility.burnLiquidityPosition(poolKey, positionManager, makerPosId);

        int256 pnl = usdReceived.toInt256() - makerPos.usdBorrowed.toInt256();
        int128 excessPerps = perpsReceived.toInt128() - makerPos.perpsBorrowed.toInt128();

        if (excessPerps < 0) {
            // Negative: buy Perp AT to pay back debt
            // PnL is negative: cost to buy back Perp AT
            pnl -= (
                UniswapV4Utility.swapExactOutputSingle(
                    router, poolKey, false, (-excessPerps).toUint128(), type(uint128).max, 0
                ).toInt256()
            );
        } else if (excessPerps > 0) {
            // Positive: sell excess Perp AT
            // PnL is positive: proceeds from selling Perp AT
            pnl +=
                UniswapV4Utility.swapExactInputSingle(router, poolKey, true, excessPerps.toUint128(), 0, 0).toInt256();
        }

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(perpId);
        int24 currentTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        int256 funding = Funding.calcPendingFundingPaymentWithLiquidityCoefficient(
            makerPos.perpsBorrowed.toInt256(),
            makerPos.entryTwPremiumX96,
            Funding.Growth({
                twPremiumX96: perp.twPremiumX96,
                twPremiumDivBySqrtPriceX96: perp.twPremiumDivBySqrtMarkX96
            }),
            Funding.calcLiquidityCoefficientInFundingPaymentByOrder(
                makerPos.liquidity,
                makerPos.tickLower,
                makerPos.tickUpper,
                perp.tickGrowthInfo.getAllFundingGrowth(
                    makerPos.tickLower,
                    makerPos.tickUpper,
                    currentTick,
                    perp.twPremiumX96,
                    perp.twPremiumDivBySqrtMarkX96
                )
            )
        );

        int256 effectiveMargin = makerPos.margin.scale6To18().toInt256() + pnl - funding;

        if (effectiveMargin < 0) {
            delete perp.makerPositions[makerPosId];
            return;
        }

        uint256 notional = Perp.calculateMakerNotional(
            sqrtPriceX96, makerPos.sqrtPriceLowerX96, makerPos.sqrtPriceUpperX96, makerPos.liquidity
        );

        uint256 liquidationFee = FullMath.mulDiv(notional, perp.liquidationFeeX96, FixedPoint96.UINT_Q96);

        // If margin after fee is below liquidation threshold, handle liquidation payout
        if (perp.leverageBounds.isPositionLiquidatable(notional, uint256(effectiveMargin), liquidationFee)) {
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            usdc.transfer(makerPos.holder, (uint256(effectiveMargin) - liquidationFee).scale18To6());
            usdc.transfer(
                msg.sender,
                FullMath.mulDiv(liquidationFee.scale18To6(), perp.liquidationFeeSplitX96, FixedPoint96.UINT_Q96)
            );
        } else if (makerPos.holder == msg.sender) {
            // If not liquidated and caller is the owner, return full margin
            usdc.transfer(msg.sender, uint256(effectiveMargin).scale18To6());
        } else {
            // Otherwise, revert
            revert InvalidClose(msg.sender, makerPos.holder, false);
        }

        delete perp.makerPositions[makerPosId];
    }

    function openTakerPosition(
        PoolId perpId,
        bool isLong,
        uint128 margin,
        uint256 leverageX96
    )
        external
        returns (uint256 takerPosId)
    {
        Perp.Info storage perp = perps[perpId];

        perp.marginBounds.validateOpeningMargin(margin);
        perp.leverageBounds.validateOpeningLeverage(leverageX96);

        uint128 perpsMoved;
        uint128 usdMoved = FullMath.mulDiv(margin.scale6To18(), leverageX96, FixedPoint96.UINT_Q96).toUint128();
        if (isLong) {
            // For long: swap USD in for Perp out
            perpsMoved = UniswapV4Utility.swapExactInputSingle(
                router, perp.poolKey, false, usdMoved, 0, perp.tradingFee
            ).toUint128();
        } else {
            // For short: swap Perp in for USD out
            perpsMoved = UniswapV4Utility.swapExactOutputSingle(
                router, perp.poolKey, true, usdMoved, type(uint128).max, perp.tradingFee
            ).toUint128();
        }

        takerPosId = perp.nextTakerPosId;
        perp.takerPositions[takerPosId] = Positions.TakerInfo({
            holder: msg.sender,
            isLong: isLong,
            size: perpsMoved,
            margin: margin,
            entryValue: usdMoved,
            entryTwPremiumX96: perp.twPremiumX96
        });
        perp.nextTakerPosId++;

        // Transfer margin from the user to the contract
        usdc.transferFrom(msg.sender, address(this), margin);
    }

    function closeTakerPosition(PoolId perpId, uint256 takerPosId) external {
        Perp.Info storage perp = perps[perpId];
        Positions.TakerInfo memory takerPos = perp.takerPositions[takerPosId];

        uint256 notionalValue;
        int256 pnl;

        // Perform the reverse swap in Uniswap V4 pool to close the position
        // For a long: sell Perp AT for USD AT (swap in Perp, get out USD)
        if (takerPos.isLong) {
            uint128 amountIn = takerPos.size;
            // Simulate swap: Perp in, USD out
            // Execute swap: Perp in, USD out
            notionalValue = UniswapV4Utility.swapExactInputSingle(router, perp.poolKey, true, amountIn, 0, 0);
            // PnL: USD received minus entry value
            pnl = (notionalValue.toInt256() - takerPos.entryValue.toInt256());
        } else {
            // For a short: buy back Perp AT with USD AT (swap in USD, get out Perp)
            uint128 amountOut = takerPos.size;
            // Simulate swap: USD in, Perp out
            // Execute swap: USD in, Perp out
            notionalValue =
                UniswapV4Utility.swapExactOutputSingle(router, perp.poolKey, false, amountOut, type(uint128).max, 0);
            // PnL: entry value minus USD paid to close
            pnl = (takerPos.entryValue.toInt256() - notionalValue.toInt256());
        }

        int256 funding = MoreSignedMath.mulDiv(
            perp.twPremiumX96 - takerPos.entryTwPremiumX96, takerPos.size.toInt256(), FixedPoint96.UINT_Q96
        );
        // Shorts pay/receive the opposite funding sign
        if (!takerPos.isLong) funding = -funding;

        // Calculate effective margin after PnL and funding
        int256 effectiveMargin = takerPos.margin.scale6To18().toInt256() + pnl - funding;

        // If margin is negative, position is liquidated
        if (effectiveMargin < 0) {
            delete perp.takerPositions[takerPosId];
            return;
        }

        uint256 liquidationFee = FullMath.mulDiv(notionalValue, perp.liquidationFeeX96, FixedPoint96.UINT_Q96);

        // If margin after fee is below liquidation threshold, handle liquidation payout
        if (perp.leverageBounds.isPositionLiquidatable(notionalValue, uint256(effectiveMargin), liquidationFee)) {
            // Liquidation payout: send remaining margin to position holder, liquidation fee to liquidator
            usdc.transfer(takerPos.holder, (uint256(effectiveMargin) - liquidationFee).scale18To6());
            usdc.transfer(
                msg.sender,
                FullMath.mulDiv(liquidationFee.scale18To6(), perp.liquidationFeeSplitX96, FixedPoint96.UINT_Q96)
            );
        } else if (takerPos.holder == msg.sender) {
            // If not liquidated and caller is the owner, return full margin
            usdc.transfer(takerPos.holder, uint256(effectiveMargin).scale18To6());
        } else {
            // Otherwise, revert
            revert InvalidClose(msg.sender, takerPos.holder, false);
        }

        delete perp.takerPositions[takerPosId];
    }

    // -----
    // HOOKS
    // -----

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: true,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: true,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    )
        internal
        override
        returns (bytes4)
    {
        PoolId poolId = key.toId();

        address msgSender = IMsgSender(sender).msgSender();
        if (msgSender != address(this)) revert InvalidCaller(msgSender, address(this));

        (uint128 tickLowerLiquidityGrossBefore,,,) = poolManager.getTickInfo(poolId, params.tickLower);
        (uint128 tickUpperLiquidityGrossBefore,,,) = poolManager.getTickInfo(poolId, params.tickUpper);

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);

        perps[poolId].updateGrowthVariables(sqrtPriceX96);

        int24 currentTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        Tick.GrowthInfo memory growthInfo = Tick.GrowthInfo({
            twPremiumX96: perps[poolId].twPremiumX96,
            twPremiumDivBySqrtPriceX96: perps[poolId].twPremiumDivBySqrtMarkX96
        });

        if (tickLowerLiquidityGrossBefore == 0) {
            perps[poolId].tickGrowthInfo.initialize(params.tickLower, currentTick, growthInfo);
        }
        if (tickUpperLiquidityGrossBefore == 0) {
            perps[poolId].tickGrowthInfo.initialize(params.tickUpper, currentTick, growthInfo);
        }

        return BaseHook.beforeAddLiquidity.selector;
    }

    function _afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata hookData
    )
        internal
        override
        returns (bytes4, BalanceDelta)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);

        perps[poolId].updatePremiumPerSecond(sqrtPriceX96);

        return (BaseHook.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function _beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    )
        internal
        override
        returns (bytes4)
    {
        PoolId poolId = key.toId();
        address msgSender = IMsgSender(sender).msgSender();
        if (msgSender != address(this)) revert InvalidCaller(msgSender, address(this));

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);

        perps[poolId].updateGrowthVariables(sqrtPriceX96);

        return BaseHook.beforeRemoveLiquidity.selector;
    }

    function _afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata hookData
    )
        internal
        override
        returns (bytes4, BalanceDelta)
    {
        PoolId poolId = key.toId();

        (uint128 tickLowerLiquidityGrossAfter,,,) = poolManager.getTickInfo(poolId, params.tickLower);
        (uint128 tickUpperLiquidityGrossAfter,,,) = poolManager.getTickInfo(poolId, params.tickUpper);

        if (tickLowerLiquidityGrossAfter == 0) {
            perps[poolId].tickGrowthInfo.clear(params.tickLower);
        }
        if (tickUpperLiquidityGrossAfter == 0) {
            perps[poolId].tickGrowthInfo.clear(params.tickUpper);
        }

        return (BaseHook.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function _beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    )
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        address msgSender = IMsgSender(sender).msgSender();
        PoolId poolId = key.toId();
        if (msgSender != address(this)) revert InvalidCaller(msgSender, address(this));

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);

        perps[poolId].updateGrowthVariables(sqrtPriceX96);

        int24 startingTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        assembly {
            tstore(poolId, startingTick)
        }

        uint24 fee = abi.decode(hookData, (uint24));
        bool exactIn = params.amountSpecified < 0;
        bool zeroForOne = params.zeroForOne;

        uint256 absAmountSpecified = exactIn ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);

        // ensure fee is non-zero and currency1 is the token specified (opening a position)
        if (fee > 0 && (exactIn && !zeroForOne) || (!exactIn && zeroForOne)) {
            uint256 feeAmount = FullMath.mulDiv(absAmountSpecified, fee, LPFeeLibrary.MAX_LP_FEE);

            // distribute fee to LPs
            poolManager.donate(key, 0, feeAmount, bytes(""));

            return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(SafeCast.toInt128(feeAmount), 0), 0);
        }

        // if no fee charged, return zero delta
        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata hookData
    )
        internal
        override
        returns (bytes4, int128)
    {
        PoolId poolId = key.toId();

        int24 startingTick;
        assembly {
            startingTick := tload(poolId)
        }

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);

        perps[poolId].updatePremiumPerSecond(sqrtPriceX96);

        int24 endingTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        Tick.GrowthInfo memory globalGrowthInfo = Tick.GrowthInfo({
            twPremiumX96: perps[poolId].twPremiumX96,
            twPremiumDivBySqrtPriceX96: perps[poolId].twPremiumDivBySqrtMarkX96
        });

        int24 crossedTick = startingTick;
        bool isInitialized;
        do {
            (crossedTick, isInitialized) =
                Tick.nextInitializedTickWithinOneWord(poolManager, poolId, crossedTick, key.tickSpacing, false);

            if (isInitialized) {
                perps[poolId].tickGrowthInfo.cross(crossedTick, globalGrowthInfo);
            }
        } while (!isInitialized || crossedTick < endingTick);

        return (BaseHook.afterSwap.selector, 0);
    }

    function _beforeDonate(
        address sender,
        PoolKey calldata key,
        uint256 amount0,
        uint256 amount1,
        bytes calldata hookData
    )
        internal
        view
        override
        returns (bytes4)
    {
        address msgSender = IMsgSender(sender).msgSender();
        if (msgSender != address(this)) revert InvalidCaller(msgSender, address(this));
        return BaseHook.beforeDonate.selector;
    }
}
