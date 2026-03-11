// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "./interfaces/IPerp.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import "./libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";

// TODO: convert to taker helper (in adjust taker and close maker, liquidate maker)
// TODO: close taker helper (adjust & liquidation)
// TODO: close maker helper (adjust & liquidation)
// TODO: roudning concerns (funding, fees, charge so dust is left in contract)
// TODO: when new mrs are checked, check for 0 notional case in all mr calcs
// TODO: remove fees from deltas for makers so that it doesnt contribute to notional value
// TODO: use balance deltas instead of both deltas
// TODO: think about changing per second values to per day, so types can be changed to 128 and per second is calculated intermediately
// TODO: get better names and clairyt on realizedpnl, unrealized pnl, margin, effective maring, equity notional
// TODO: if margin detla == 0 dont maek external call
// TODO: think about liquidation fee contrbuting to mr calc in adjusts 
// TODO: use clear mark vs index vs amm price names
// TODO: use clear debt / liquidity value terminollgy for makers
// TODO: restrict margin withdrawal when it brings min margin under min open margin

/// @dev ABOUT
/// 

/// @dev DEFINITIONS
/// 

/// @dev UNISWAP & AMM MECHANICS
/// 

/// @dev MAKER POSITIONS
/// 

/// @dev TAKER POSITIONS
/// 

/// @dev FUNDING
/// 

/// @dev FEES
/// 

/// @dev PRICE IMPACT
/// 

/// @dev LIQUIDATION
/// 

/// @dev BAD DEBT
/// 

contract Perp is IPerp, IUnlockCallback, ERC721 {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    IPerpFactory public immutable PERP_FACTORY;
    IBeacon public immutable BEACON;
    IPricing public immutable PRICING;
    IFunding public immutable FUNDING;
    IFees public immutable FEES;
    IMarginRatios public immutable MARGIN_RATIOS;
    IPriceImpact public immutable PRICE_IMPACT;
    uint32 public immutable EMA_WINDOW;
    Currency public immutable CURRENCY_0;
    Currency public immutable CURRENCY_1;
    PoolId public immutable POOL_ID;

    address public feeController;
    uint256 public uncollectedFees;

    uint256 public nextPosId = 1;
    mapping(uint256 => Position) public positions;
    mapping(uint256 => MakerDetails) public makerDetails;
    mapping(uint256 => TakerDetails) public takerDetails;

    uint256 public emaIndexX96;
    uint256 public emaMarkX96;
    uint256 public lastTouch;

    int256 public fundingPerSecondX96;
    int256 public cumlFundingX96;
    int256 public cumlFundingDivSqrtPX96;
    mapping(int24 => TickInfo) public ticks;

    uint256 public cumlBadDebtX96;

    uint256 public insurance;

    uint256 public longOI;
    uint256 public shortOI;

    uint256 public cumlUtilFeesX96;
    uint256 public utilFeePerSecX96;

    string private _name;
    string private _symbol;

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* CONSTRUCTOR                                                */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    constructor(
        IPerpFactory perpFactory,
        IBeacon beacon,
        IPricing pricing,
        IFunding funding,
        IFees fees,
        IMarginRatios marginRatios,
        IPriceImpact priceImpact,
        uint24 emaWindow,
        address _feeController,
        string memory name_,
        string memory symbol_,
        uint256 beaconIndexX96,
        PoolKey memory _poolKey
    ) {
        PERP_FACTORY = perpFactory;
        BEACON = beacon;
        PRICING = pricing;
        FUNDING = funding;
        FEES = fees;
        MARGIN_RATIOS = marginRatios;
        PRICE_IMPACT = priceImpact;
        EMA_WINDOW = emaWindow;
        feeController = _feeController;
        _name = name_;
        _symbol = symbol_;

        emaMarkX96 = emaIndexX96 = beaconIndexX96;

        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        POOL_ID = _poolKey.toId();

        lastTouch = block.timestamp;
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* FEE CONTROLLER ACTIONS                                     */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function setFeeController(address _feeController) external {
        if (msg.sender != feeController) revert CallerNotFeeController();
        feeController = _feeController;
    }

    function collectFees(address recipient) external {
        if (msg.sender != feeController) revert CallerNotFeeController();
        SafeTransferLib.safeTransfer(USDC, recipient, uncollectedFees);
        uncollectedFees = 0;
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* MAKER ACTIONS                                              */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function openMaker(address holder, uint128 margin, uint128 liquidity, int24 tickLower, int24 tickUpper, uint256 maxAmt0In, uint256 maxAmt1In) external returns (uint256 posId) {
        if (holder == address(0)) revert InvalidHolder();
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (liquidity == 0) revert LiquidityTooLow();
        if (tickLower < MIN_TICK || tickUpper > MAX_TICK) revert TicksOutOfBounds();

        Snapshot memory snap = accrue();

        posId = nextPosId++;
        _mint(holder, posId);
        
        if (!isTickInitialized(tickLower)) initTick(tickLower, snap.tick);
        if (!isTickInitialized(tickUpper)) initTick(tickUpper, snap.tick);

        LiqParams memory liqParams = LiqParams(tickLower, tickUpper, liquidity.toInt256(), bytes32(posId));
        (int256 perpDelta, int256 usdDelta) = callUni(MODIFY_LIQUIDITY, abi.encode(liqParams));

        if (perpDelta.abs() > maxAmt0In || usdDelta.abs() > maxAmt1In) revert MaximumAmountExceeded();
        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        uint256 notional = perpValue(perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96) + usdDelta.abs();
        if (notional == 0) revert NotionalTooLow();

        uint256 mr = margin.fullMulDiv(SCALE_1E6, notional);
        (uint24 initMr, uint24 liquidationMr) = MARGIN_RATIOS.makerMarginRatios();
        if (mr < initMr) revert MarginRatioTooLow();

        refreshRates(snap.markX96, snap.indexX96);

        (int256 fundingBelow, int256 fundingIn, int256 fundingDivSqrtPIn) = cumlFunding(tickLower, tickUpper, snap.tick);

        positions[posId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liquidationMr);
        makerDetails[posId] = MakerDetails(liquidity, tickLower, tickUpper, fundingBelow, fundingIn, fundingDivSqrtPIn);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
        emit MakerOpened();
    }

    // liquidity delta should be positive when adding liquidity and negative when removing; 0 to collect fees
    function adjustMaker(uint256 posId, int256 marginDelta, int128 liquidityDelta, uint256 amt0Limit, uint256 amt1Limit) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];

        Snapshot memory snap = accrue();

        LiqParams memory config = LiqParams(maker.tickLower, maker.tickUpper, liquidityDelta, bytes32(posId));
        (int256 perpDelta, int256 usdDelta) = callUni(MODIFY_LIQUIDITY, abi.encode(config));

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        if (liquidityDelta > 0) {
            if (perpDelta.abs() > amt0Limit || usdDelta.abs() > amt1Limit) revert MaximumAmountExceeded();
        } else if (liquidityDelta < 0) {
            if (perpDelta.abs() < amt0Limit || usdDelta.abs() < amt1Limit) revert MinimumAmountInsufficient();
        }

        int128 netLiquidity = maker.liquidity.toInt128() + liquidityDelta;
        int256 netPerpDelta = pos.perpDelta + perpDelta;
        int256 netUsdDelta = pos.usdDelta + usdDelta;

        int256 _perpValue = perpValue(netPerpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96).toInt256();
        int256 notional = (netPerpDelta > 0 ? _perpValue : -_perpValue) + netUsdDelta;
        uint256 _liquidityValue = liquidityValue(maker, snap.sqrtMarkX96, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);
        int256 pnl = _liquidityValue.toInt256() - notional;

        int256 funding = makerFeesAccrued(pos, maker, snap.tick);
        int256 equity = pos.margin.toInt256() + marginDelta + pnl - funding;
        if (equity < 0) revert NegativePositionEquity();

        uint256 mr = equity.toUint256().fullMulDiv(SCALE_1E6, notional.toUint256());
        if (mr != 0 && mr < pos.liqMarginRatio) revert MarginRatioTooLow();

        if (netLiquidity != 0) {
            // keep as maker pos
            positions[posId] = Position((equity - pnl).toUint256().toUint128(), netPerpDelta, netUsdDelta, cumlFundingX96, pos.liqMarginRatio);
            (int256 fundingBelow, int256 fundingIn, int256 fundingDivSqrtPIn) = cumlFunding(maker.tickLower, maker.tickUpper, snap.tick);
            makerDetails[posId] = MakerDetails(netLiquidity.toUint256().toUint128(), maker.tickLower, maker.tickUpper, fundingBelow, fundingIn, fundingDivSqrtPIn);
        } else {
            // close maker pos
            if (netPerpDelta != 0) {
                // convert to taker pos
                (, uint24 liquidationMr) = MARGIN_RATIOS.takerMarginRatios();
                positions[posId] = Position((equity - pnl + netUsdDelta).toUint256().toUint128(), netPerpDelta, 0, cumlFundingX96, liquidationMr);
                takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilFeesX96);

                // okay if new taker < init mr / min open margin - will be liquidatable if so

                // state updates; e.g. utilization
                if (netPerpDelta > 0) longOI += perpDelta.abs();
                else shortOI += perpDelta.abs();
            } else {
                if (!isTickInitialized(maker.tickLower)) clear(maker.tickLower);
                if (!isTickInitialized(maker.tickUpper)) clear(maker.tickUpper);
                // pure close, no residual
                SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(equity - pnl + netUsdDelta)); // TODO: clean ownerof

                _burn(posId);
                delete positions[posId];
            }

            delete makerDetails[posId];
        }

        refreshRates(snap.markX96, snap.indexX96);

        if (marginDelta > 0) SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), marginDelta.abs());
        else if (marginDelta < 0) SafeTransferLib.safeTransfer(USDC, msg.sender, marginDelta.abs());
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* TAKER ACTIONS                                              */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function openTaker(address holder, uint128 margin, int256 perpDelta, uint256 amt1Limit) external returns (uint256 posId) {
        if (holder == address(0)) revert InvalidHolder();
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (perpDelta == 0) revert ZeroDelta();

        posId = nextPosId++;
        _mint(holder, posId);

        Snapshot memory snap = accrue();
        SwapResult memory sr = takerSwap(perpDelta, snap);

        bool long = perpDelta > 0;
        if (long) longOI += perpDelta.abs();
        else shortOI += perpDelta.abs();

        if (long && sr.usdDelta.abs() > amt1Limit) revert MaximumAmountExceeded();
        if (!long && sr.usdDelta.abs() < amt1Limit) revert MinimumAmountInsufficient();

        uint256 mr = margin.fullMulDiv(SCALE_1E6, sr.perpValue);
        (uint24 initMr, uint24 liquidationMr) = MARGIN_RATIOS.takerMarginRatios();
        if (mr < initMr) revert MarginRatioTooLow();
        
        refreshRates(sr.markX96, snap.indexX96);

        positions[posId] = Position(margin, perpDelta, sr.usdDelta, cumlFundingX96, liquidationMr);
        takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilFeesX96);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin + sr.totalFeeAmt);
        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);
        emit TakerOpened();
    }

    function adjustTaker(uint256 posId, int256 marginDelta, int256 perpDelta, uint256 amt1Limit) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];

        Snapshot memory snap = accrue();
        SwapResult memory sr = takerSwap(perpDelta, snap);

        bool long = perpDelta > 0;
        int256 netPerpDelta = pos.perpDelta + perpDelta;
        int256 netUsdDelta = pos.usdDelta + sr.usdDelta;

        if (pos.perpDelta > 0) longOI -= pos.perpDelta.abs();
        else shortOI -= pos.perpDelta.abs();
        if (long) longOI += perpDelta.abs();
        else shortOI += perpDelta.abs();

        if (long && sr.usdDelta.abs() > amt1Limit) revert MaximumAmountExceeded();
        if (!long && sr.usdDelta.abs() < amt1Limit) revert MinimumAmountInsufficient();

        refreshRates(sr.markX96, snap.indexX96);

        int256 feesAccrued = takerFeesAccrued(pos, takerDetails[posId]);

        // settle outstanding usd balance from pool actions, funding accrued since entry and adl payment for bad debt
        int256 equity = pos.margin.toInt256() + netUsdDelta - feesAccrued - int256(sr.totalFeeAmt) + marginDelta;
        if (equity < 0) revert NegativePositionEquity();

        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);

        uint256 mr = equity.toUint256().fullMulDiv(SCALE_1E6, sr.perpValue);
        if (mr != 0 && mr < pos.liqMarginRatio) revert MarginRatioTooLow();

        if (netPerpDelta != 0) {
            // if (perpValue(netPerpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96) == 0) revert NotionalTooLow();
            positions[posId] = Position(equity.toUint256().toUint128(), netPerpDelta, 0, cumlFundingX96, pos.liqMarginRatio);
            takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilFeesX96);

            emit TakerAdjusted();
        } else {
            SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(equity)); // TODO: clean ownerof

            _burn(posId);
            delete positions[posId];
            delete takerDetails[posId];
            emit TakerClosed();
        }

        if (marginDelta > 0) SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), uint256(marginDelta));
        else if (marginDelta < 0) SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(-marginDelta)); // TODO: clean ownerof
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* LIQUIDATOR ACTIONS                                         */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function liquidateMaker(uint256 posId) external {
        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];

        Snapshot memory snap = accrue();
        // TODO: not sure to use deltas or liquidity vals here
        uint256 notionalBefore = perpValue(pos.perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96) + pos.usdDelta.abs();

        LiqParams memory config = LiqParams(maker.tickLower, maker.tickUpper, -maker.liquidity.toInt256(), bytes32(posId));
        (int256 perpDelta, int256 usdDelta) = callUni(MODIFY_LIQUIDITY, abi.encode(config));

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        if (!isTickInitialized(maker.tickLower)) clear(maker.tickLower);
        if (!isTickInitialized(maker.tickUpper)) clear(maker.tickUpper);

        int256 netPerpDelta = pos.perpDelta + perpDelta;
        int256 netUsdDelta = pos.usdDelta + usdDelta;

        int256 _perpValue = perpValue(netPerpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96).toInt256();
        int256 notional = (netPerpDelta > 0 ? _perpValue : -_perpValue) + netUsdDelta;
        uint256 _liquidityValue = liquidityValue(maker, snap.sqrtMarkX96, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);
        int256 pnl = _liquidityValue.toInt256() - notional;

        int256 funding = makerFeesAccrued(pos, maker, snap.tick);
        uint256 liquidationFeeAmt = notional.toUint256().fullMulDiv(FEES.liqFee(), SCALE_1E6);

        int256 equity = pos.margin.toInt256() + pnl - funding - liquidationFeeAmt.toInt256();

        uint256 mr = equity.toUint256().fullMulDiv(SCALE_1E6, notionalBefore);
        if (mr > pos.liqMarginRatio) revert NotLiquidatable();

        // close maker pos
        if (netPerpDelta != 0) {
            // convert to taker pos
            (, uint24 liquidationMr) = MARGIN_RATIOS.takerMarginRatios();
            positions[posId] = Position((equity - pnl + netUsdDelta).toUint256().toUint128(), netPerpDelta, 0, cumlFundingX96, liquidationMr);
            takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilFeesX96);
            // okay if new taker < init mr / min open margin

            // state updates; e.g. oi
            if (netPerpDelta > 0) longOI += perpDelta.abs();
            else shortOI += perpDelta.abs();
        } else {
            // pure close, no residual
            SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(equity - pnl + netUsdDelta)); // TODO: clean ownerof

            _burn(posId);
            delete positions[posId];
        }

        if (equity < 0) socializeBadDebt(equity.abs()); // TODO: i think issue here that maker creates bad debt and residual position is underwater and now is further into bad debt
        delete makerDetails[posId];

        refreshRates(snap.markX96, snap.indexX96);

        SafeTransferLib.safeTransfer(USDC, msg.sender, liquidationFeeAmt);
    }

    function liquidateTaker(uint256 posId) external {
        Position memory pos = positions[posId];

        Snapshot memory snap = accrue();
        uint256 notionalBefore = perpValue(pos.perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);

        SwapResult memory sr = takerSwap(-pos.perpDelta, snap);

        int256 netUsdDelta = pos.usdDelta + sr.usdDelta;

        if (pos.perpDelta > 0) longOI -= pos.perpDelta.abs();
        else shortOI -= pos.perpDelta.abs();

        refreshRates(sr.markX96, snap.indexX96);

        int256 feesAccrued = takerFeesAccrued(pos, takerDetails[posId]);
        uint256 liquidationFeeAmt = sr.perpValue.fullMulDiv(FEES.liqFee(), SCALE_1E6);

        // settle outstanding usd balance from pool actions, funding accrued since entry and adl payment for bad debt
        int256 equity = pos.margin.toInt256() + netUsdDelta - feesAccrued - int256(sr.totalFeeAmt) - int256(liquidationFeeAmt);

        if (equity < 0) socializeBadDebt(equity.abs());

        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);

        uint256 mr = equity.toUint256().fullMulDiv(SCALE_1E6, notionalBefore);
        if (mr < pos.liqMarginRatio) revert MarginRatioTooLow();

        SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(equity)); // TODO: clean ownerof
        SafeTransferLib.safeTransfer(USDC, msg.sender, liquidationFeeAmt);

        _burn(posId);
        delete positions[posId];
        delete takerDetails[posId];
        emit TakerClosed();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* INTERNAL HELPERS                                           */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function takerSwap(int256 perpDelta, Snapshot memory snap) internal returns (SwapResult memory sr) {
        bool zeroForOne = perpDelta < 0;
        uint160 sqrtPriceLimitX96 = zeroForOne ? UNISWAP_MIN_SQRT_PRICE : UNISWAP_MAX_SQRT_PRICE;

        SwapParams memory swapParams = SwapParams(zeroForOne, perpDelta, sqrtPriceLimitX96);
        (sr.perpDelta, sr.usdDelta) = callUni(SWAP, abi.encode(swapParams));

        if (sr.perpDelta == 0 || sr.usdDelta == 0) revert ZeroDelta();
        if (sr.perpDelta != perpDelta) revert InsufficientLiquidityToFill(); // TODO: think about rounding here +/- 1

        int24 tick;
        uint160 sqrtMarkX96;
        (tick, sqrtMarkX96, sr.markX96) = getState();

        crossTicks(snap.tick, tick, zeroForOne);

        (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);
        if (sqrtMarkX96 < sqrtMin || sqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();
        if (sqrtMarkX96 < MIN_SQRT_PRICE_X96 || sqrtMarkX96 > MAX_SQRT_PRICE_X96) revert PriceImpactTooHigh();

        sr.perpValue = perpValue(sr.perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);
        if (sr.perpValue == 0) revert NotionalTooLow();

        uint256 volume = sr.usdDelta.abs();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees();
        uint256 creatorFeeAmt = volume.mulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = volume.mulDiv(insuranceFee, SCALE_1E6);
        uint256 lpFeeAmt = volume.mulDiv(lpFee, SCALE_1E6);
        
        uncollectedFees += creatorFeeAmt;
        insurance += insuranceFeeAmt;
        callUni(DONATE, abi.encode(lpFeeAmt));

        sr.protocolFeeAmt = volume.mulDiv(PERP_FACTORY.protocolFee(), SCALE_1E6);
        sr.totalFeeAmt = creatorFeeAmt + lpFeeAmt + insuranceFeeAmt + sr.protocolFeeAmt;
    }

    function socializeBadDebt(uint256 badDebt) internal {
        if (badDebt <= insurance) {
            insurance -= badDebt;
        } else {
            badDebt -= insurance;
            insurance = 0;
        }
        cumlBadDebtX96 += badDebt.fullMulDiv(Q96, longOI + shortOI);
    }

    function takerFeesAccrued(Position memory pos, TakerDetails memory td) internal view returns (int256) {
        int256 funding = fullMulDivSigned(pos.perpDelta, cumlFundingX96 - pos.lastCumlFundingX96, Q96);
        uint256 utilizationFee = (cumlUtilFeesX96 - td.lastCumlUtilFeesX96).fullMulDiv(pos.perpDelta.abs(), Q96);
        uint256 socializedBadDebt = (cumlBadDebtX96 - td.lastCumlBadDebtX96).mulDiv(pos.perpDelta.abs(), Q96);
        return funding + utilizationFee.toInt256() + socializedBadDebt.toInt256();
    }

    // TODO: maybe take snapshot
    function perpValue(int256 perpDelta, uint256 markX96, uint256 indexX96, uint256 _emaMarkX96, uint256 _emaIndexX96) internal view returns (uint256) {
        uint256 fairPrice = PRICING.fairPrice(markX96, indexX96, _emaMarkX96, _emaIndexX96);
        return perpDelta.abs().fullMulDiv(fairPrice, Q96);
    }

    // TODO: maybe take snapshot
    function liquidityValue(MakerDetails memory maker, uint160 sqrtMarkX96, uint256 markX96, uint256 indexX96, uint256 _emaMarkX96, uint256 _emaIndexX96) internal view returns (uint256) {
        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(maker.tickUpper);
        (uint256 perps, uint256 usd) = LiquidityAmounts.getAmountsForLiquidity(sqrtMarkX96, sqrtPriceLowerX96, sqrtPriceUpperX96, maker.liquidity);
        return perpValue(perps.toInt256(), markX96, indexX96, _emaMarkX96, _emaIndexX96) + usd;
    }

    function poolKey() internal view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, NULL_HOOKS);
    }

    function getState() internal view returns (int24 tick, uint160 sqrtMarkX96, uint256 markX96) {
        (sqrtMarkX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, Q96);
    }

    function accrue() internal returns (Snapshot memory snap) {
        (snap.tick, snap.sqrtMarkX96, snap.markX96) = getState();
        snap.indexX96 = BEACON.index();

        uint256 dt = block.timestamp - lastTouch;

        int256 fundingAccruedX96 = fundingPerSecondX96 * dt.toInt256();
        cumlFundingX96 += fundingAccruedX96;
        cumlFundingDivSqrtPX96 += fullMulDivSigned(fundingAccruedX96, INT_Q96, snap.sqrtMarkX96);

        cumlUtilFeesX96 += utilFeePerSecX96.fullMulDiv(dt * snap.markX96, Q96);

        (snap.emaMarkX96, snap.emaIndexX96) = emas(snap.markX96, snap.indexX96, dt);
    }

    function refreshRates(uint256 newMarkX96, uint256 newIndexX96) internal {
        uint256 dt = block.timestamp - lastTouch;
        lastTouch = block.timestamp;

        (emaMarkX96, emaIndexX96) = emas(newMarkX96, newIndexX96, dt);

        int256 fundingPerDayX96 = FUNDING.funding(emaMarkX96, emaIndexX96, emaMarkX96, emaIndexX96);
        fundingPerSecondX96 = fundingPerDayX96 / INTERVAL.toInt256();
        
        uint24 utilizationFee = FEES.utilFee();
        utilFeePerSecX96 = utilizationFee.fullMulDiv(Q96, INTERVAL * SCALE_1E6);
    }

    function emas(uint256 markObsX96, uint256 indexObsX96, uint256 dt) public view returns (uint256 markEmaX96, uint256 indexEmaX96) {
        if (dt == 0) return (emaMarkX96, emaIndexX96);

        // alpha = e^(-dt/tau)
        uint256 alpha = (-dt.divWad(EMA_WINDOW).toInt256()).expWad().toUint256();

        // newEma = (lastEma * alpha) + (obs * [1 - alpha])
        markEmaX96 = (emaMarkX96 * alpha + markObsX96 * (WAD - alpha)) / WAD;
        indexEmaX96 = (emaIndexX96 * alpha + indexObsX96 * (WAD - alpha)) / WAD;
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* ERC721 METADATA                                            */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function tokenURI(uint256) public pure override returns (string memory) {
        return "";
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* UNISWAP V4 POOL ACTIONS                                    */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    /// @notice Unlocks the pool manager, passing on a specified action and encoded params
    /// @dev This function can take an invalid action but will revert when UnlockCallback is called
    /// @param action The action number to execute
    /// @param encodedParams The encoded parameters for the action
    /// @return c0Delta The delta of the currency0 balance of the pool
    /// @return c1Delta The delta of the currency1 balance of the pool
    function callUni(uint8 action, bytes memory encodedParams) internal returns (int256 c0Delta, int256 c1Delta) {
        // encode action and encodedParams into bytes that are sent with an unlock call to the pool manager
        // the pool manager will call UnlockCallback and pass this to data to it
        bytes memory unlockData = abi.encode(action, encodedParams);
        (c0Delta, c1Delta) = abi.decode(POOL_MANAGER.unlock(unlockData), (int256, int256));
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata data) external returns (bytes memory encodedDelta) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();

        // decode action to take and related encoded params to input
        (uint8 action, bytes memory encodedParams) = abi.decode(data, (uint8, bytes));

        // use specified action to decode params and call the corresponding function
        BalanceDelta balanceDelta;

        if (action == MODIFY_LIQUIDITY) {
            BalanceDelta feesAccrued;
            LiqParams memory params = abi.decode(encodedParams, (LiqParams));
            (balanceDelta, feesAccrued) = POOL_MANAGER.modifyLiquidity(poolKey(), params, "");
            balanceDelta = balanceDelta + feesAccrued;
        } else if (action == SWAP) {
            balanceDelta = POOL_MANAGER.swap(poolKey(), abi.decode(encodedParams, (SwapParams)), "");
        } else if (action == DONATE) {
            balanceDelta = POOL_MANAGER.donate(poolKey(), 0, abi.decode(encodedParams, (uint256)), "");
        }

        int256 currency0Delta = balanceDelta.amount0();
        int256 currency1Delta = balanceDelta.amount1();
        
        // with delta > 0, PoolManager owes this contract delta ERC6909 tokens
        // use up the positive delta by minting the same amount of ERC6909 tokens to this contract
        // with delta < 0, this contract owes |delta| ERC6909 tokens to PoolManager
        // clear the negative delta by burning the same amount of this contract's ERC6909 tokens
        if (currency0Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_0.toId(), currency0Delta.toUint256());
        else if (currency0Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_0.toId(), (-currency0Delta).toUint256());

        if (currency1Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_1.toId(), currency1Delta.toUint256());
        else if (currency1Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_1.toId(), (-currency1Delta).toUint256());

        return abi.encode(currency0Delta, currency1Delta);
    }

    function isTickInitialized(int24 tick) internal view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,,,) = StateLibrary.getTickInfo(POOL_MANAGER, POOL_ID, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    /// @notice Initializes a specified tick in State.ticks
    /// @dev Call this when a maker position is opened (non-zero liquidity) and the ticks defining the range have not
    /// been initialized yet. We assume all cumulative funding updates before a tick was initialized happened below it.
    /// @param tick The tick to initialize
    /// @param currentTick The perp's current tick
    function initTick(int24 tick, int24 currentTick) internal {
        // If tick is less than or equal to the current tick, we set its values to the global cumulative funding values
        // to match the assumption that all cumulative funding updates happened below a newly initialized tick.
        if (tick <= currentTick) {
            // ticks[tick] = TickInfo(cumlFundingX96, cumlFundingDivSqrtPX96);
            ticks[tick].cumlFundingOppX96 = cumlFundingX96;
            ticks[tick].cumlFundingDivSqrtPOppX96 = cumlFundingDivSqrtPX96;
        }
        // otherwise, the tick's values are kept zeroed to represent 0 growth above the tick
    }

    /// @notice Crosses all initialized ticks from a starting tick to an ending tick
    /// @dev Call this when sqrt price moves. Starting tick is assumed to already have been crossed, so it wont be
    /// crossed again. Ending tick will be crossed
    /// @param startingTick The starting tick
    /// @param endingTick The ending tick
    function crossTicks(
        int24 startingTick,
        int24 endingTick,
        bool zeroForOne
    ) internal {
        // nextInitializedTickWithinOneWord returns ticks less than OR EQUAL to tick passed in, so we decrement to
        // move past starting tick if going downward to avoid duplicate crossing
        int24 tick = zeroForOne ? startingTick - 1 : startingTick;
        bool isInitialized;

        while (true) {
            (tick, isInitialized) = nextInitializedTickWithinOneWord(tick, zeroForOne);

            if (zeroForOne ? tick < endingTick : tick > endingTick) {
                // we've passed the ending tick, so we break
                break;
            } else {
                // else we haven't passed the ending tick yet, so we cross the tick
                if (isInitialized) {
                    // Each value is updated as: current cumulative - stored cumulative outside
                    // This flip recalculates the tick’s cumulative funding by subtracting growth that occurred
                    // on the side just crossed into, so the stored value continues to represent cumulative funding
                    // on the opposite side (which has now switched).
                    TickInfo storage tickInfo = ticks[tick];
                    tickInfo.cumlFundingOppX96 = cumlFundingX96 - tickInfo.cumlFundingOppX96;
                    tickInfo.cumlFundingDivSqrtPOppX96 = cumlFundingDivSqrtPX96 - tickInfo.cumlFundingDivSqrtPOppX96;
                }
                // if going downward, we decrement to move past the tick so we don't cross it again
                if (zeroForOne) tick--;
            }
        }
    }

    /// @notice Clears a tick in State.ticks
    /// @dev Call this when a maker position is closed (zero liquidity) and the ticks defining the range are not
    /// used by any other maker positions
    /// @param tick The tick to clear
    function clear(int24 tick) internal {
        delete ticks[tick];
    }

    /// @notice Calculates cumulative funding between particular ranges
    /// @param lowerTick The lower tick of the range
    /// @param upperTick The upper tick of the range
    /// @param currentTick The perp's current tick
    /// @return cumlFundingBelowX96 Cumulative funding if updates were only counted below the lower tick
    /// @return cumlFundingWithinX96 Cumulative funding if updates were only counted within the range
    /// @return cumlFundingDivSqrtPWithinX96 Cuml funding / sqrt price if updates were only counted within the range
    function cumlFunding(int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96)
    {
        TickInfo storage tickLower = ticks[lowerTick];
        TickInfo storage tickUpper = ticks[upperTick];

        int256 cumlFundingDivSqrtPBelowLowerX96; // cumlFundingDivSqrtPX96 below lower tick
        int256 cumlFundingBelowUpperX96; // cumlFundingX96 below upper tick
        int256 cumlFundingDivSqrtPBelowUpperX96; // cumlFundingDivSqrtPX96 below upper tick

        if (currentTick >= lowerTick) {
            // if current tick above lowertick, then stored values represent cumulative funding below it
            cumlFundingBelowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = tickLower.cumlFundingDivSqrtPOppX96;
        } else {
            // otherwise, we derive cumulative funding on the same side of the lower tick by taking the current global
            // cumulative and subtracting updates that happened above it
            cumlFundingBelowX96 = cumlFundingX96 - tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = cumlFundingDivSqrtPX96 - tickLower.cumlFundingDivSqrtPOppX96;
        }

        if (currentTick >= upperTick) {
            // if current tick above upper tick, then stored values represent cumulative funding below it
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = tickUpper.cumlFundingDivSqrtPOppX96;
        } else {
            // otherwise, we derive cumulative funding on the same side of the upper tick by taking the current global
            // cumulative and subtracting updates that happened above it
            cumlFundingBelowUpperX96 = cumlFundingX96 - tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = cumlFundingDivSqrtPX96 - tickUpper.cumlFundingDivSqrtPOppX96;
        }

        // we can take cumulative funding below the upper tick and subtract the cumulative funding below the lower tick
        // to get the cumulative funding only within the range
        cumlFundingWithinX96 = cumlFundingBelowUpperX96 - cumlFundingBelowX96;
        cumlFundingDivSqrtPWithinX96 = cumlFundingDivSqrtPBelowUpperX96 - cumlFundingDivSqrtPBelowLowerX96;
    }

    /// @notice Calculates the funding component for a maker’s remaining inventory, as if their held perps contributed
    /// to position size. Makers aren’t directionally exposed until trades move their balance beyond the initial
    /// inventory (e.g., if starting with 10 perps: 10 → 11 perps = short, or 10 → 9 perps = long, but 10 = no size).
    /// @dev No funding is accrued from a maker's inventory when the price is above the maker's range since their
    /// entire holdings are converted to usd (must hold usd to serve downward price moves)
    /// @param currentTick The perp's current tick
    /// @return funding The funding component for the maker position
    function makerInventoryFunding(int24 tickLower, int24 tickUpper, int24 currentTick, uint128 liquidity, int256 entryCumlFundingBelowX96, int256 entryCumlFundingDivSqrtPWithinX96, int256 entryCumlFundingWithinX96)
        internal
        view
        returns (int256)
    {
        uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96) =
            cumlFunding(tickLower, tickUpper, currentTick);

        // Calculating funding below the maker's range:
        // get the amount of perps held by the maker when price is below the maker's range. Recall that makers sell off
        // usd and buy perps for downward price moves, so they hold their max perp amount when price is below the range
        uint256 perpAmtBelow = LiquidityAmounts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, liquidity);

        // calculate funding accrued per perp held while price was below the range since entry and multiply by the
        // number of perps held by this position when price is below range
        int256 deltaCumlFundingBelowX96 = cumlFundingBelowX96 - entryCumlFundingBelowX96;
        int256 fundingBelow = fullMulDivSigned(perpAmtBelow.toInt256(), deltaCumlFundingBelowX96, Q96);

        // Calculating funding within the maker's range:
        // recall that liquidity * (1 / √mark — 1 / √upper) is the amount of perp contracts held by the maker when
        // price = mark. We must multiply this by the funding accrued per perp since entry (delta cumulatives) to get
        // the funding owed while price was within the range: liquidity * funding * (1 / √mark — 1 / √upper). This
        // can be represented as liquidity * (funding / √mark — funding / √upper)

        // Ignoring liquidity, first part of the second term (funding / √mark) is just ΔcumlFundingDivSqrtPWithinX96
        int256 fundingDivSqrtMarkX96 = cumlFundingDivSqrtPWithinX96 - entryCumlFundingDivSqrtPWithinX96;

        // For the second term, since sqrt upper is constant, we can take ΔcumlFundingWithinX96 and divide by sqrt upper
        int256 deltaCumlFundingWithinX96 = cumlFundingWithinX96 - entryCumlFundingWithinX96;
        int256 fundingDivSqrtUpperX96 = fullMulDivSigned(deltaCumlFundingWithinX96, INT_Q96, sqrtUpperX96);

        // (1 / √mark — 1 / √upper)
        int256 rangeComponentX96 = fundingDivSqrtMarkX96 - fundingDivSqrtUpperX96;

        // liquidity * (1 / √mark — 1 / √upper)
        int256 fundingWithin = fullMulDivSigned(liquidity.toInt256(), rangeComponentX96, Q96);

        return fundingBelow + fundingWithin;
    }

    /// @notice Calculates the funding payment of an open maker or taker position
    /// @dev This should be called after updateCumlFunding() to account for the time passed since the last update. If
    /// `payment` is positive, then that amount is paid by the holder. If negative, that amount is sent to the holder.
    // the base funding payment is the position size * funding accrued per perp since entry. Perp delta is negative
    // if short, so payment's signage is corrected. Maker perp delta will always be <=0 since perps are sent in
    // if maker, we calculate funding using the amount of perps sent / received over time as position size
    // i.e. (funding for a maker's remaining inventory over time - funding for starting inventory (payment is <= 0))
    function makerFeesAccrued(Position memory pos, MakerDetails memory maker, int24 tick) internal view returns (int256) {
        int256 baseFunding = fullMulDivSigned(pos.perpDelta, cumlFundingX96 - pos.lastCumlFundingX96, Q96);
        
        uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96) =
            cumlFunding(maker.tickLower, maker.tickUpper, tick);

        // Calculating funding below the maker's range:
        // get the amount of perps held by the maker when price is below the maker's range. Recall that makers sell off
        // usd and buy perps for downward price moves, so they hold their max perp amount when price is below the range
        uint256 perpAmtBelow = LiquidityAmounts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, maker.liquidity);

        // calculate funding accrued per perp held while price was below the range since entry and multiply by the
        // number of perps held by this position when price is below range
        int256 deltaCumlFundingBelowX96 = cumlFundingBelowX96 - maker.lastCumlFundingBelowX96;
        int256 fundingBelow = fullMulDivSigned(perpAmtBelow.toInt256(), deltaCumlFundingBelowX96, Q96);

        // Calculating funding within the maker's range:
        // recall that liquidity * (1 / √mark — 1 / √upper) is the amount of perp contracts held by the maker when
        // price = mark. We must multiply this by the funding accrued per perp since entry (delta cumulatives) to get
        // the funding owed while price was within the range: liquidity * funding * (1 / √mark — 1 / √upper). This
        // can be represented as liquidity * (funding / √mark — funding / √upper)

        // Ignoring liquidity, first part of the second term (funding / √mark) is just ΔcumlFundingDivSqrtPWithinX96
        int256 fundingDivSqrtMarkX96 = cumlFundingDivSqrtPWithinX96 - maker.lastCumlFundingDivSqrtPWithinX96;

        // For the second term, since sqrt upper is constant, we can take ΔcumlFundingWithinX96 and divide by sqrt upper
        int256 deltaCumlFundingWithinX96 = cumlFundingWithinX96 - maker.lastCumlFundingWithinX96;
        int256 fundingDivSqrtUpperX96 = fullMulDivSigned(deltaCumlFundingWithinX96, INT_Q96, sqrtUpperX96);

        // (1 / √mark — 1 / √upper)
        int256 rangeComponentX96 = fundingDivSqrtMarkX96 - fundingDivSqrtUpperX96;

        // liquidity * (1 / √mark — 1 / √upper)
        int256 fundingWithin = fullMulDivSigned(maker.liquidity.toInt256(), rangeComponentX96, Q96);

        int256 funding = baseFunding + fundingBelow + fundingWithin;
        uint256 utilizationFee = 0; // TODO: utilization fee calculation based on shifting price (may be same as funding)
        return utilizationFee.toInt256() - funding;
    }

    /// @notice Returns `floor(x * y / d)` where `x` and `y` are signed integers and `d` is an unsigned integer
    /// @dev This function uses FixedPointMathLib.fullMulDiv. This function reverts if `d` is zero.
    /// @param a The first signed integer
    /// @param b The second signed integer
    /// @param denominator The denominator
    /// @return result The result of the multiplication and division
    function fullMulDivSigned(int256 a, int256 b, uint256 denominator) internal pure returns (int256 result) {
        // convert the signed integers to unsigned while keeping track of the resulting sign after multiplication
        uint256 unsignedA = FixedPointMathLib.abs(a);
        uint256 unsignedB = FixedPointMathLib.abs(b);
        bool negative = ((a < 0 && b > 0) || (a > 0 && b < 0)) ? true : false;

        // use fullMulDiv to calculate absolute value of result, then convert back to a signed integer and add signage
        uint256 unsignedResult = FixedPointMathLib.fullMulDiv(unsignedA, unsignedB, denominator);
        return negative ? -SafeCastLib.toInt256(unsignedResult) : SafeCastLib.toInt256(unsignedResult);
    }

    /// @notice Returns the next initialized tick contained in the same word (or adjacent word) as the tick that is
    /// either
    /// to the left (less than or equal to) or right (greater than) of the given tick
    /// @param tick The starting tick
    /// @param lte Whether to search for the next initialized tick to the left (less than or equal to the starting tick)
    /// @return next The next initialized or uninitialized tick up to 256 ticks away from the current tick
    /// @return initialized Whether the next tick is initialized, as the function only searches within up to 256 ticks
    function nextInitializedTickWithinOneWord(
        int24 tick,
        bool lte
    ) internal view returns (int24 next, bool initialized) {
        unchecked {
            int24 compressed = TickBitmap.compress(tick, TICK_SPACING);

            if (lte) {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
                // all the 1s at or to the right of the current bitPos
                uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
                uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, POOL_ID, wordPos) & mask;

                // if there are no initialized ticks to the right of or at the current tick, return rightmost in the
                // word
                initialized = masked != 0;
                // overflow/underflow is possible, but prevented externally by limiting both tickSpacing and tick
                next = initialized
                    ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * TICK_SPACING
                    : (compressed - int24(uint24(bitPos))) * TICK_SPACING;
            } else {
                // start from the word of the next tick, since the current tick state doesn't matter
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
                // all the 1s at or to the left of the bitPos
                uint256 mask = ~((1 << bitPos) - 1);
                uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, POOL_ID, wordPos) & mask;

                // if there are no initialized ticks to the left of the current tick, return leftmost in the word
                initialized = masked != 0;
                // overflow/underflow is possible, but prevented externally by limiting both tickSpacing and tick
                next = initialized
                    ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * TICK_SPACING
                    : (compressed + int24(uint24(type(uint8).max - bitPos))) * TICK_SPACING;
            }
        }
    }
}
