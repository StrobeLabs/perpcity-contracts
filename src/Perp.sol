// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "./interfaces/IPerp.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import "./libraries/Constants.sol";
import {UniV4Router} from "./libraries/UniV4Router.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {UnlockCallback} from "./UnlockCallback.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {Funding} from "./libraries/Funding.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

contract Perp is IPerp, UnlockCallback, ERC721 {
    using FixedPointMathLib for *;
    using SafeCastLib for *;
    using Funding for Funding.State;

    IPerpFactory public immutable PERP_FACTORY;
    IBeacon public immutable BEACON;
    IFees public immutable FEES;
    IMarginRatios public immutable MARGIN_RATIOS;
    IPriceImpact public immutable PRICE_IMPACT;
    uint32 public immutable EMA_WINDOW;

    Currency public immutable CURRENCY_0;
    Currency public immutable CURRENCY_1;

    PoolId public immutable POOL_ID;

    string private _name;
    string private _symbol;

    address public feeRecipient;
    uint256 public uncollectedFees;

    uint256 public nextPosId = 1;
    mapping(uint256 => Position) public positions;
    mapping(uint256 => MakerDetails) public makerDetails;
    mapping(uint256 => TakerDetails) public takerDetails;

    uint256 public protocolFee;

    uint256 public emaIndexX96;
    uint256 public emaMarkX96;
    uint256 public lastTouch;

    Funding.State public fundingState;

    int256 public cumlFundingX96;
    uint256 public cumlBadDebtX96;

    uint256 insurance;

    uint256 public longOI;
    uint256 public shortOI;

    uint256 public cumlUtilizationX96;
    uint256 public utilFeePerSecX96;
    uint128 public undonatedUtilFees;

    constructor(
        IPerpFactory perpFactory,
        IBeacon beacon,
        IFees fees,
        IMarginRatios marginRatios,
        IPriceImpact priceImpact,
        uint24 emaWindow,
        address _feeRecipient,
        uint256 _protocolFee,
        string memory name_,
        string memory symbol_,
        uint256 beaconIndexX96,
        PoolKey memory _poolKey
    ) {
        PERP_FACTORY = perpFactory;
        BEACON = beacon;
        FEES = fees;
        MARGIN_RATIOS = marginRatios;
        PRICE_IMPACT = priceImpact;
        EMA_WINDOW = emaWindow;
        feeRecipient = _feeRecipient;
        protocolFee = _protocolFee;
        _name = name_;
        _symbol = symbol_;

        emaMarkX96 = emaIndexX96 = beaconIndexX96;

        CURRENCY_0 = _poolKey.currency0;
        CURRENCY_1 = _poolKey.currency1;
        POOL_ID = _poolKey.toId();

        lastTouch = block.timestamp;
    }

    function updateProtocolFee() external {
        protocolFee = PERP_FACTORY.protocolFee();
    }

    function setFeeRecipient(address _feeRecipient) external {
        if (msg.sender != feeRecipient) revert CallerNotFeeRecipient();
        feeRecipient = _feeRecipient;
    }

    function collectFees() external {
        if (msg.sender != feeRecipient) revert CallerNotFeeRecipient();
        SafeTransferLib.safeTransfer(USDC, msg.sender, uncollectedFees);
    }

    // TODO: potentially rename maxamtin
    // TODO: change typing of maxins to uint256
    function openMaker(address holder, uint256 margin, uint256 liquidity, int24 tickLower, int24 tickUpper, uint128 maxAmt0In, uint128 maxAmt1In) external {
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (liquidity == 0) revert LiquidityTooLow();
        if (tickLower < MIN_TICK || tickUpper > MAX_TICK) revert TicksOutOfBounds();

        (uint160 sqrtMarkX96, int24 currentTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);
        
        // check if ticks defining the maker's range are initialized in Uniswap before the liquidity is added
        // if not, initialize them in our funding state using startTick as the current tick
        if (!UniV4Router.isTickInitialized(POOL_ID, tickLower)) fundingState.initTick(tickLower, currentTick);
        if (!UniV4Router.isTickInitialized(POOL_ID, tickUpper)) fundingState.initTick(tickUpper, currentTick);

        UniV4Router.LiquidityConfig memory config;
        config = UniV4Router.LiquidityConfig(poolKey(), nextPosId, true, tickLower, tickUpper, liquidity, maxAmt0In, maxAmt1In);

        // execute the modify liquidity action using an encoded config & obtain encoded deltas of the tokens moved
        // decode deltas and assign them to the position. They will be negative (or zero) since tokens are sent in
        bytes memory encodedDeltas = UniV4Router.executeAction(UniV4Router.MODIFY_LIQUIDITY, abi.encode(config));
        (int256 perpDelta, int256 usdDelta) = abi.decode(encodedDeltas, (int256, int256));
        // it's okay if one delta is zero (e.g. a maker specifies a range above or below current tick) but not both
        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        uint256 notional = perpDelta.abs().fullMulDiv(sqrtMarkX96, UINT_Q96) + usdDelta.abs();
        if (notional == 0) revert NotionalTooLow();

        uint256 mr = margin.fullMulDiv(SCALE_1E6, notional);
        (uint24 open, uint24 liq) = MARGIN_RATIOS.makerMarginRatios();
        // ensure margin ratio is within bounds
        if (mr < open) revert MarginRatioTooLow();

        updateEmasAndRates(markX96, indexX96);

        positions[nextPosId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liq);

        (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96) = fundingState.cumlFundingRanges(tickLower, tickUpper, currentTick);
        makerDetails[nextPosId] = MakerDetails(tickLower, tickUpper, cumlFundingBelowX96, cumlFundingWithinX96, cumlFundingDivSqrtPWithinX96);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
        _mint(holder, nextPosId++);

        emit MakerOpened();
    }

    // TODO: rename unspecifiedAmountLimit
    // update typing of unspecifiedAmountLimit to uint256
    // TODO: util fee needs to be donated somewhere
    function openTaker(address holder, bool long, uint256 margin, uint24 marginRatio, uint128 unspecifiedAmountLimit) external {
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        (uint24 open, uint24 liq) = MARGIN_RATIOS.takerMarginRatios();
        if (marginRatio < open) revert MarginRatioTooLow();

        (uint160 sqrtMarkX96, int24 startTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        uint256 notional = margin.mulDiv(SCALE_1E6, marginRatio);
        if (notional == 0) revert NotionalTooLow();

        uint160 sqrtPriceLimitX96 = long ? UNISWAP_MAX_SQRT_PRICE : UNISWAP_MIN_SQRT_PRICE;
        UniV4Router.SwapConfig memory config;
        config = UniV4Router.SwapConfig(poolKey(), long, !long, notional, sqrtPriceLimitX96, unspecifiedAmountLimit);

        bytes memory encodedDeltas = UniV4Router.executeAction(UniV4Router.SWAP, abi.encode(config));
        (int256 perpDelta, int256 usdDelta) = abi.decode(encodedDeltas, (int256, int256));
        
        if (perpDelta == 0 || usdDelta == 0) revert ZeroDelta();
        // TODO: think about rounding here +/- 1
        if (notional != usdDelta.abs()) revert InsufficientLiquidityToFill();

        (uint160 newSqrtMarkX96, int24 endTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 newMarkX96 = newSqrtMarkX96.fullMulDiv(newSqrtMarkX96, UINT_Q96);

        // TODO: call calc emas (without storing mark ema with old price, and pass that)
        (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(markX96, indexX96, emaMarkX96, emaIndexX96);
        if (newSqrtMarkX96 < sqrtMin || newSqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();

        fundingState.crossTicks(POOL_MANAGER, POOL_ID, startTick, endTick, TICK_SPACING, !long);

        // TODO: get utiliztion fee in this call as well (idk if possible, may depend on ois)
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees();

        uint256 creatorFeeAmt = notional.mulDiv(creatorFee, SCALE_1E6);
        uint256 lpFeeAmt = notional.mulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = notional.mulDiv(protocolFee, SCALE_1E6);

        uint256 insuranceFeeAmt = notional.mulDiv(insuranceFee, SCALE_1E6);
        insurance += insuranceFeeAmt.toUint128();

        if (long) longOI += perpDelta.abs().toUint128();
        else shortOI += perpDelta.abs().toUint128();
        
        updateEmasAndRates(newMarkX96, indexX96);

        positions[nextPosId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liq);
        takerDetails[nextPosId] = TakerDetails(cumlBadDebtX96, cumlUtilizationX96);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin + creatorFeeAmt + lpFeeAmt + insuranceFeeAmt);
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(PERP_FACTORY), protocolFeeAmt);

        _mint(holder, nextPosId++);
        emit TakerOpened();
    }

    // TODO: rename unspecifiedAmountLimit
    // TODO: update typing of unspecifiedAmountLimit to uint256
    // TODO: donate util fee somewhere
    function adjustTaker(uint256 posId, int256 marginDelta, int256 perpDelta, uint128 unspecifiedAmountLimit) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];
        bool buyingPerps = perpDelta > 0;

        (uint160 sqrtMarkX96, int24 startTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        uint160 sqrtPriceLimitX96 = buyingPerps ? UNISWAP_MAX_SQRT_PRICE : UNISWAP_MIN_SQRT_PRICE;
        UniV4Router.SwapConfig memory config;
        config = UniV4Router.SwapConfig(poolKey(), buyingPerps, buyingPerps, perpDelta.abs(), sqrtPriceLimitX96, unspecifiedAmountLimit);

        bytes memory encodedDeltas = UniV4Router.executeAction(UniV4Router.SWAP, abi.encode(config));
        (int256 swapPerpDelta, int256 swapUsdDelta) = abi.decode(encodedDeltas, (int256, int256));

        uint256 notionalForFees = swapUsdDelta.abs();
        (uint256 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees();
        uint256 creatorFeeAmt = notionalForFees.mulDiv(creatorFee, SCALE_1E6);
        uint256 lpFeeAmt = notionalForFees.mulDiv(lpFee, SCALE_1E6);
        // TODO: need to donate lp fees
        uint256 protocolFeeAmt = notionalForFees.mulDiv(protocolFee, SCALE_1E6);
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(PERP_FACTORY), protocolFeeAmt);

        uint256 insuranceFeeAmt = notionalForFees.mulDiv(insuranceFee, SCALE_1E6);
        insurance += insuranceFeeAmt.toUint128();

        uint256 totalFees = creatorFeeAmt + lpFeeAmt + insuranceFeeAmt + protocolFeeAmt;

        if (swapPerpDelta == 0 || swapUsdDelta == 0) revert ZeroDelta();
        // TODO: think about rounding here +/- 1
        if (perpDelta != swapPerpDelta) revert InsufficientLiquidityToFill();

        (uint160 newSqrtMarkX96, int24 endTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 newMarkX96 = newSqrtMarkX96.fullMulDiv(newSqrtMarkX96, UINT_Q96);

        // TODO: call calc emas (without storing mark ema with old price, and pass that)
        (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(markX96, indexX96, emaMarkX96, emaIndexX96);
        if (newSqrtMarkX96 < sqrtMin || newSqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();

        fundingState.crossTicks(POOL_MANAGER, POOL_ID, startTick, endTick, TICK_SPACING, !buyingPerps);

        if (pos.perpDelta > 0) longOI -= pos.perpDelta.abs();
        else shortOI -= pos.perpDelta.abs();

        int256 newPerpDelta = pos.perpDelta + swapPerpDelta;
        if (newPerpDelta > 0) longOI += newPerpDelta.abs();
        else if (newPerpDelta < 0) shortOI += newPerpDelta.abs();

        updateEmasAndRates(newMarkX96, indexX96);

        int256 newUsdDelta = pos.usdDelta + swapUsdDelta;

        // TODO: replace with actual funding calc call
        // int256 funding = fundingState.payment(pos, startTick);
        int256 funding = 0;

        uint256 utilizationFeeAmt = calcUtilFeeAmt(pos.perpDelta, takerDetails[posId].lastCumlUtilizationX96);

        uint256 adl = (cumlBadDebtX96 - takerDetails[posId].lastCumlBadDebtX96).mulDiv(pos.perpDelta.abs(), UINT_Q96);

        // settle outstanding usd balance from pool actions, funding accrued since entry and adl payment for bad debt
        int256 newEquity = int256(pos.margin) + newUsdDelta - funding - int256(utilizationFeeAmt) - int256(adl) - int256(totalFees);

        if (newPerpDelta != 0) {
            int256 newMargin = newEquity + marginDelta;
            if (newMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();

            // multiply by mark instead of sqrt mark
            uint256 notional = newPerpDelta.abs().fullMulDiv(sqrtMarkX96, UINT_Q96);
            if (notional == 0) revert NotionalTooLow();

            uint256 mr = uint256(newMargin).fullMulDiv(SCALE_1E6, notional);
            if (mr < pos.liqMarginRatio) revert MarginRatioTooLow();

            positions[posId] = Position(uint256(newMargin), newPerpDelta, newUsdDelta, cumlFundingX96, pos.liqMarginRatio);
            takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilizationX96);

            if (marginDelta > 0) SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), uint256(marginDelta));
            else if (marginDelta < 0) SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(-marginDelta)); // TODO: clean ownerof

            emit TakerAdjusted();
        } else {
            if (newEquity > 0) SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(newEquity)); // TODO: clean ownerof
            else if (newEquity < 0) revert NegativePositionEquity(); // liquidate instead

            _burn(posId);
            delete positions[posId];
            delete takerDetails[posId];
            emit TakerClosed();
        }
    }

    // TODO: update typing of minAmt0Out and minAmt1Out to uint256
    function closeMaker(uint256 posId, uint128 minAmt0Out, uint128 minAmt1Out) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];
        MakerDetails memory posMakerDetails = makerDetails[posId];
        int24 tickLower = posMakerDetails.tickLower;
        int24 tickUpper = posMakerDetails.tickUpper;

        (uint160 sqrtMarkX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        uint128 liquidity = StateLibrary.getPositionLiquidity(POOL_MANAGER, POOL_ID, bytes32(posId));

        UniV4Router.LiquidityConfig memory config;
        config = UniV4Router.LiquidityConfig(poolKey(), posId, false, tickLower, tickUpper, liquidity, minAmt0Out, minAmt1Out);

        bytes memory encodedDeltas = UniV4Router.executeAction(UniV4Router.MODIFY_LIQUIDITY, abi.encode(config));
        (int256 perpDelta, int256 usdDelta) = abi.decode(encodedDeltas, (int256, int256));

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        // clear ticks that were also cleared in corresponding Uniswap pool (they would no longer be initialized)
        if (!UniV4Router.isTickInitialized(POOL_ID, tickLower)) fundingState.clear(tickLower);
        if (!UniV4Router.isTickInitialized(POOL_ID, tickUpper)) fundingState.clear(tickUpper);

        updateEmasAndRates(markX96, indexX96);

        int256 pnl = pos.usdDelta + usdDelta;

        // TODO: replace with actual funding calc call
        // int256 funding = fundingState.payment(pos, startTick);
        int256 funding = 0;

        int256 equity = int256(pos.margin) + pnl - funding;

        int256 netPerpDelta = pos.perpDelta + perpDelta;
        if (netPerpDelta != 0) {

            if (equity < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
            uint256 takerMargin = uint256(equity);

            (, uint24 liq) = MARGIN_RATIOS.takerMarginRatios();
            positions[nextPosId] = Position(takerMargin, netPerpDelta, 0, cumlFundingX96, liq);
            takerDetails[nextPosId] = TakerDetails(cumlBadDebtX96, cumlUtilizationX96);

            // TODO: may not have to disallow closes that result in a negative equity taker position
            // uint256 notional = 0;  // TODO: multiply netPerpDelta by mark price
            

            // TODO: think about what disallows a close (negative maker equity, negative residual taker equity, etc.)
            // int256 takerEquity = equity + takerCloseUsdDelta;
            // if (takerEquity < 0) revert NegativePositionEquity();

            if (netPerpDelta > 0) longOI += netPerpDelta.abs();
            else shortOI += netPerpDelta.abs();

            emit MakerConvertedToTaker();
        } else {
            delete positions[posId];
        }

        _burn(posId);
        delete makerDetails[posId];
        emit MakerClosed();
    }

    function liquidateMaker(uint256 posId) external {
        Position memory pos = positions[posId];
        MakerDetails memory posMakerDetails = makerDetails[posId];
        int24 tickLower = posMakerDetails.tickLower;
        int24 tickUpper = posMakerDetails.tickUpper;

        (uint160 sqrtMarkX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        uint128 liquidity = StateLibrary.getPositionLiquidity(POOL_MANAGER, POOL_ID, bytes32(posId));

        UniV4Router.LiquidityConfig memory config;
        config = UniV4Router.LiquidityConfig(poolKey(), posId, false, tickLower, tickUpper, liquidity, 0, 0);

        bytes memory encodedDeltas = UniV4Router.executeAction(UniV4Router.MODIFY_LIQUIDITY, abi.encode(config));
        (int256 perpDelta, int256 usdDelta) = abi.decode(encodedDeltas, (int256, int256));

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        // clear ticks that were also cleared in corresponding Uniswap pool (they would no longer be initialized)
        if (!UniV4Router.isTickInitialized(POOL_ID, tickLower)) fundingState.clear(tickLower);
        if (!UniV4Router.isTickInitialized(POOL_ID, tickUpper)) fundingState.clear(tickUpper);

        updateEmasAndRates(markX96, indexX96);

        int256 pnl = pos.usdDelta + usdDelta;

        // TODO: replace with actual funding calc call
        // int256 funding = fundingState.payment(pos, startTick);
        int256 funding = 0;

        uint24 liquidationFee = FEES.liqFee();
        uint256 notional = pos.perpDelta.abs().fullMulDiv(sqrtMarkX96, UINT_Q96);// TODO: use mark not sqrt mark
        uint256 liquidationFeeAmt = notional.mulDiv(liquidationFee, SCALE_1E6);

        int256 equity = int256(pos.margin) + pnl - funding - int256(liquidationFeeAmt);
        // TODO: handle negative equity case
        uint256 mr = uint256(equity).fullMulDiv(SCALE_1E6, notional);

        if (mr > pos.liqMarginRatio) revert NotLiquidatable();

        int256 netPerpDelta = pos.perpDelta + perpDelta;
        if (netPerpDelta != 0) {

            if (equity < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
            uint256 takerMargin = uint256(equity);

            (, uint24 liq) = MARGIN_RATIOS.takerMarginRatios();
            positions[nextPosId] = Position(takerMargin, netPerpDelta, 0, cumlFundingX96, liq);
            takerDetails[nextPosId] = TakerDetails(cumlBadDebtX96, cumlUtilizationX96);

            // TODO: may not have to disallow closes that result in a negative equity taker position
            // uint256 notional = 0;  // TODO: multiply netPerpDelta by mark price
            

            // TODO: think about what disallows a close (negative maker equity, negative residual taker equity, etc.)
            // int256 takerEquity = equity + takerCloseUsdDelta;
            // if (takerEquity < 0) revert NegativePositionEquity();

            if (netPerpDelta > 0) longOI += netPerpDelta.abs();
            else shortOI += netPerpDelta.abs();

            emit MakerConvertedToTaker();
        } else {
            delete positions[posId];
        }

        _burn(posId);
        delete makerDetails[posId];
        emit MakerLiquidated();
    }

    function liquidateTaker(uint256 posId) external {
        (uint160 sqrtMarkX96, int24 startTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        Position memory pos = positions[posId];

        // swap enture position perp delta back
        bool long = pos.perpDelta > 0;
        uint160 sqrtPriceLimitX96 = long ? UNISWAP_MIN_SQRT_PRICE : UNISWAP_MAX_SQRT_PRICE;
        uint128 unspecifiedAmountLimit = long ? 0 : type(uint128).max;
        UniV4Router.SwapConfig memory config;
        config = UniV4Router.SwapConfig(poolKey(), long, long, pos.perpDelta.abs(), sqrtPriceLimitX96, unspecifiedAmountLimit);
        bytes memory encodedDeltas = UniV4Router.executeAction(UniV4Router.SWAP, abi.encode(config));
        (int256 swapPerpDelta, int256 swapUsdDelta) = abi.decode(encodedDeltas, (int256, int256));

        if (swapPerpDelta == 0 || swapUsdDelta == 0) revert ZeroDelta();
        if (pos.perpDelta.abs() != swapPerpDelta.abs()) revert InsufficientLiquidityToFill();
        
        // check price impact
        (uint160 newSqrtMarkX96, int24 endTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 newMarkX96 = newSqrtMarkX96.fullMulDiv(newSqrtMarkX96, UINT_Q96);

        fundingState.crossTicks(POOL_MANAGER, POOL_ID, startTick, endTick, TICK_SPACING, !long);
        
        (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(markX96, indexX96, emaMarkX96, emaIndexX96);
        if (newSqrtMarkX96 < sqrtMin || newSqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();

        uint256 notionalForFees = swapUsdDelta.abs();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = (0,0,0);
        uint256 creatorFeeAmt = notionalForFees.mulDiv(creatorFee, SCALE_1E6);
        uint256 lpFeeAmt = notionalForFees.mulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = notionalForFees.mulDiv(protocolFee, SCALE_1E6);
        uint256 insuranceFeeAmt = notionalForFees.mulDiv(insuranceFee, SCALE_1E6);
        uint256 totalFees = creatorFeeAmt + lpFeeAmt + insuranceFeeAmt + protocolFeeAmt;
        // TODO: transfer fees as needed

        // calculate fees (inlcudin liq fee), pnl, funding, etc
        int256 pnl = pos.usdDelta + swapUsdDelta;
        int256 funding = 0; // TODO: replace with actual funding calc call

        uint256 utilizationFeeAmt = calcUtilFeeAmt(pos.perpDelta, takerDetails[posId].lastCumlUtilizationX96);
        int256 adl = 0;

        uint256 liquidationFeeAmt = notionalForFees.mulDiv(FEES.liqFee(), SCALE_1E6);

        int256 equity = int256(pos.margin) + pnl - funding - int256(totalFees) - int256(utilizationFeeAmt) - int256(adl) - int256(liquidationFeeAmt);

        // calculate margin ratio
        uint256 notional = pos.perpDelta.abs().fullMulDiv(newSqrtMarkX96, UINT_Q96);// TODO: use mark not sqrt mark
        uint256 mr = uint256(equity).fullMulDiv(SCALE_1E6, notional);
        if (mr > pos.liqMarginRatio) revert NotLiquidatable();

        // transfers
        SafeTransferLib.safeTransfer(USDC, ownerOf(posId), uint256(equity)); // TODO: clean ownerof
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), uint256(liquidationFeeAmt));

        updateEmasAndRates(newMarkX96, indexX96);

        _burn(posId);
        delete positions[posId];
        delete takerDetails[posId];
        emit TakerLiquidated();
    }

    function poolKey() internal view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, NULL_HOOKS);
    }

    function updateCumls(uint160 sqrtMarkX96) internal {
        fundingState.updateCumlFunding(sqrtMarkX96);

        uint256 timeSinceLastUpdate = block.timestamp - lastTouch;

        // TODO: get this somewhere else
        uint256 priceX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);

        cumlUtilizationX96 += utilFeePerSecX96.fullMulDiv(timeSinceLastUpdate * priceX96, UINT_Q96);
    }

    function updateEmasAndRates(uint256 newMarkX96, uint256 newIndexX96) internal {
        uint256 dt = block.timestamp - lastTouch;

        uint256 _emaMarkX96 = calcEma(emaMarkX96, newMarkX96, dt);
        uint256 _emaIndexX96 = calcEma(emaIndexX96, newIndexX96, dt);
        emaMarkX96 = _emaMarkX96;
        emaIndexX96 = _emaIndexX96;

        fundingState.updateFundingPerSecond(_emaMarkX96, _emaIndexX96);
        
        // TODO: maybe directly query fee per sec?
        uint24 utilizationFee = FEES.utilFee();
        utilFeePerSecX96 = utilizationFee.fullMulDiv(UINT_Q96, INTERVAL * SCALE_1E6);

        lastTouch = block.timestamp;
    }

    function calcEma(uint256 lastEma, uint256 obs, uint256 dt) internal view returns (uint256) {
        if (dt == 0) return lastEma;

        // alpha = e^(-dt/tau)
        uint256 alphaWad = (-dt.divWad(EMA_WINDOW).toInt256()).expWad().toUint256();

        // newEma = (lastEma * alpha) + (obs * [1 - alpha])
        return (lastEma * alphaWad + obs * (WAD - alphaWad)) / WAD;
    }

    function calcUtilFeeAmt(int256 perpDelta, uint256 entryCumlUtilizationX96) internal view returns (uint256) {
        // (delta cuml utilization per position size) * taker notional position size
        return (cumlUtilizationX96 - entryCumlUtilizationX96).fullMulDiv(perpDelta.abs(), UINT_Q96);
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function tokenURI(uint256) public pure override returns (string memory) {
        return "";
    }
}
