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
import {Funding} from "./libraries/Funding.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

contract Perp is IPerp, IUnlockCallback, ERC721 {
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

    address public feeController;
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

    uint256 public insurance;

    uint256 public longOI;
    uint256 public shortOI;

    uint256 public cumlUtilizationX96;
    uint256 public utilFeePerSecX96;
    uint128 public undonatedUtilFees;

    string private _name;
    string private _symbol;

    constructor(
        IPerpFactory perpFactory,
        IBeacon beacon,
        IFees fees,
        IMarginRatios marginRatios,
        IPriceImpact priceImpact,
        uint24 emaWindow,
        address _feeController,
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
        feeController = _feeController;
        protocolFee = _protocolFee;
        _name = name_;
        _symbol = symbol_;

        emaMarkX96 = emaIndexX96 = beaconIndexX96;

        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        POOL_ID = _poolKey.toId();

        lastTouch = block.timestamp;
    }

    function updateProtocolFee() external {
        protocolFee = PERP_FACTORY.protocolFee();
    }

    function setFeeController(address _feeController) external {
        if (msg.sender != feeController) revert CallerNotFeeController();
        feeController = _feeController;
    }

    function collectFees(address recipient) external {
        if (msg.sender != feeController) revert CallerNotFeeController();
        SafeTransferLib.safeTransfer(USDC, recipient, uncollectedFees);
        uncollectedFees = 0;
    }

    function openMaker(address holder, uint256 margin, uint128 liquidity, int24 tickLower, int24 tickUpper, uint256 maxAmt0In, uint256 maxAmt1In) external returns (uint256 posId) {
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (liquidity == 0) revert LiquidityTooLow();
        if (tickLower < MIN_TICK || tickUpper > MAX_TICK) revert TicksOutOfBounds();

        posId = nextPosId++;

        (uint160 sqrtMarkX96, int24 currentTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);
        
        // check if ticks defining the maker's range are initialized in Uniswap before the liquidity is added
        // if not, initialize them in our funding state using startTick as the current tick
        if (!isTickInitialized(tickLower)) fundingState.initTick(tickLower, currentTick);
        if (!isTickInitialized(tickUpper)) fundingState.initTick(tickUpper, currentTick);

        // LiquidityConfig memory config = LiquidityConfig(posId, true, tickLower, tickUpper, liquidity, maxAmt0In, maxAmt1In);
        ModifyLiquidityParams memory uniswapParams = ModifyLiquidityParams(tickLower, tickUpper, liquidity.toInt256(), bytes32(posId));

        // execute the modify liquidity action using an encoded config & obtain encoded deltas of the tokens moved
        // decode deltas and assign them to the position. They will be negative (or zero) since tokens are sent in
        (int256 perpDelta, int256 usdDelta) = callUniV4(MODIFY_LIQUIDITY, abi.encode(uniswapParams));

        if (perpDelta.abs() > maxAmt0In || usdDelta.abs() > maxAmt1In) revert MaximumAmountExceeded();

        // it's okay if one delta is zero (e.g. a maker specifies a range above or below current tick) but not both
        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        uint256 notional = perpDelta.abs().fullMulDiv(sqrtMarkX96, UINT_Q96) + usdDelta.abs();
        if (notional == 0) revert NotionalTooLow();

        uint256 mr = margin.fullMulDiv(SCALE_1E6, notional);
        (uint24 open, uint24 liq) = MARGIN_RATIOS.makerMarginRatios();
        // ensure margin ratio is within bounds
        if (mr < open) revert MarginRatioTooLow();

        updateEmasAndRates(markX96, indexX96);

        positions[posId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liq);

        (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96) = fundingState.cumlFundingRanges(tickLower, tickUpper, currentTick);
        makerDetails[posId] = MakerDetails(liquidity, tickLower, tickUpper, cumlFundingBelowX96, cumlFundingWithinX96, cumlFundingDivSqrtPWithinX96);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
        _mint(holder, posId);

        emit MakerOpened();
    }

    // TODO: rename unspecifiedAmountLimit
    // TODO: util fee needs to be donated somewhere
    // TODO: take int256 notional instead of margin + margin ratio (would have to calculatmargin ratio then); maybe
    function openTaker(address holder, bool long, uint256 margin, uint24 marginRatio, uint256 unspecifiedAmountLimit) external returns (uint256 posId) {
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        (uint24 open, uint24 liq) = MARGIN_RATIOS.takerMarginRatios();
        if (marginRatio < open) revert MarginRatioTooLow();

        posId = nextPosId++;

        (uint160 sqrtMarkX96, int24 startTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        uint256 notional = margin.mulDiv(SCALE_1E6, marginRatio);
        if (notional == 0) revert NotionalTooLow();

        SwapParams memory swapParams = usdDeltaToSwapParams(long ? -notional.toInt256() : notional.toInt256());
        (int256 perpDelta, int256 usdDelta) = callUniV4(SWAP, abi.encode(swapParams));

        // TODO: we know deltaToCheck based on amt specified sign since this is an open
        if (swapParams.amountSpecified < 0) {
            // for exact input, ensure the output amount is not less than the minimum specified
            int256 deltaToCheck = swapParams.zeroForOne ? usdDelta : perpDelta;
            if (deltaToCheck.abs() < unspecifiedAmountLimit) revert MinimumAmountInsufficient();
        } else {
            // for exact output, ensure the input amount is not greater than the maximum specified
            int256 deltaToCheck = swapParams.zeroForOne ? perpDelta : usdDelta;
            if (deltaToCheck.abs() > unspecifiedAmountLimit) revert MaximumAmountExceeded();

        }
        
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
        (uint256 totalFeeAmt, uint256 protocolFeeAmt) = calcVolumeFees(notional);

        if (long) longOI += perpDelta.abs().toUint128();
        else shortOI += perpDelta.abs().toUint128();
        
        updateEmasAndRates(newMarkX96, indexX96);

        positions[posId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liq);
        takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilizationX96);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin + totalFeeAmt);
        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), protocolFeeAmt);

        _mint(holder, posId);
        emit TakerOpened();
    }

    function adjustMaker(uint256 posId, int256 marginDelta, int128 liquidityDelta, uint256 currency0Limit, uint256 currency1Limit) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();
        Position memory pos = positions[posId];
        MakerDetails memory posMakerDetails = makerDetails[posId];
        int24 tickLower = posMakerDetails.tickLower;
        int24 tickUpper = posMakerDetails.tickUpper;
        
    }

    // TODO: rename unspecifiedAmountLimit
    // TODO: donate util fee somewhere
    function adjustTaker(uint256 posId, int256 marginDelta, int256 perpDelta, uint256 unspecifiedAmountLimit) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];
        bool buyingPerps = perpDelta > 0;

        (uint160 sqrtMarkX96, int24 startTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        SwapParams memory swapParams = perpDeltaToSwapParams(perpDelta);
        (int256 swapPerpDelta, int256 swapUsdDelta) = callUniV4(SWAP, abi.encode(swapParams));

        if (swapParams.amountSpecified < 0) {
            // for exact input, ensure the output amount is not less than the minimum specified
            int256 deltaToCheck = swapParams.zeroForOne ? swapPerpDelta : swapPerpDelta;
            if (deltaToCheck.abs() < unspecifiedAmountLimit) revert MinimumAmountInsufficient();
        } else {
            // for exact output, ensure the input amount is not greater than the maximum specified
            int256 deltaToCheck = swapParams.zeroForOne ? swapPerpDelta : swapPerpDelta;
            if (deltaToCheck.abs() > unspecifiedAmountLimit) revert MaximumAmountExceeded();
        }

        uint256 notionalForFees = swapUsdDelta.abs();
        (uint256 totalFeeAmt, uint256 protocolFeeAmt) = calcVolumeFees(notionalForFees);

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
        int256 newEquity = int256(pos.margin) + newUsdDelta - funding - int256(utilizationFeeAmt) - int256(adl) - int256(totalFeeAmt);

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

    function closeMaker(uint256 posId, uint256 minAmt0Out, uint256 minAmt1Out) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];
        MakerDetails memory posMakerDetails = makerDetails[posId];
        int24 tickLower = posMakerDetails.tickLower;
        int24 tickUpper = posMakerDetails.tickUpper;

        (uint160 sqrtMarkX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
        uint256 indexX96 = BEACON.index();

        updateCumls(sqrtMarkX96);

        int256 liquidityDelta = -posMakerDetails.liquidity.toInt256();
        // LiquidityConfig memory config = LiquidityConfig(posId, false, tickLower, tickUpper, liquidity, minAmt0Out, minAmt1Out);
        ModifyLiquidityParams memory config = ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));

        (int256 perpDelta, int256 usdDelta) = callUniV4(MODIFY_LIQUIDITY, abi.encode(config));

        if (perpDelta.abs() < minAmt0Out || usdDelta.abs() < minAmt1Out) revert MinimumAmountInsufficient();

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        // clear ticks that were also cleared in corresponding Uniswap pool (they would no longer be initialized)
        if (!isTickInitialized(tickLower)) fundingState.clear(tickLower);
        if (!isTickInitialized(tickUpper)) fundingState.clear(tickUpper);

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

        int256 liquidityDelta = -posMakerDetails.liquidity.toInt256();
        // LiquidityConfig memory config = LiquidityConfig(posId, false, tickLower, tickUpper, liquidity, 0, 0);
        ModifyLiquidityParams memory config = ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));

        (int256 perpDelta, int256 usdDelta) = callUniV4(MODIFY_LIQUIDITY, abi.encode(config));

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        // clear ticks that were also cleared in corresponding Uniswap pool (they would no longer be initialized)
        if (!isTickInitialized(tickLower)) fundingState.clear(tickLower);
        if (!isTickInitialized(tickUpper)) fundingState.clear(tickUpper);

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
        (int256 swapPerpDelta, int256 swapUsdDelta) = callUniV4(SWAP, abi.encode(perpDeltaToSwapParams(-pos.perpDelta)));

        if (swapPerpDelta == 0 || swapUsdDelta == 0) revert ZeroDelta();
        if (pos.perpDelta.abs() != swapPerpDelta.abs()) revert InsufficientLiquidityToFill();
        
        // check price impact
        (uint160 newSqrtMarkX96, int24 endTick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        uint256 newMarkX96 = newSqrtMarkX96.fullMulDiv(newSqrtMarkX96, UINT_Q96);

        fundingState.crossTicks(POOL_MANAGER, POOL_ID, startTick, endTick, TICK_SPACING, !(pos.perpDelta > 0));
        
        (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(markX96, indexX96, emaMarkX96, emaIndexX96);
        if (newSqrtMarkX96 < sqrtMin || newSqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();

        uint256 notionalForFees = swapUsdDelta.abs();

        (uint256 totalFeeAmt, uint256 protocolFeeAmt) = calcVolumeFees(notionalForFees);
        // TODO: transfer fees as needed

        // calculate fees (inlcudin liq fee), pnl, funding, etc
        int256 pnl = pos.usdDelta + swapUsdDelta;
        int256 funding = 0; // TODO: replace with actual funding calc call

        uint256 utilizationFeeAmt = calcUtilFeeAmt(pos.perpDelta, takerDetails[posId].lastCumlUtilizationX96);
        int256 adl = 0;

        uint256 liquidationFeeAmt = notionalForFees.mulDiv(FEES.liqFee(), SCALE_1E6);

        int256 equity = int256(pos.margin) + pnl - funding - int256(totalFeeAmt) - int256(utilizationFeeAmt) - int256(adl) - int256(liquidationFeeAmt);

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

    function calcVolumeFees(uint256 notional) internal returns (uint256 totalFeeAmt, uint256 protocolFeeAmt) {
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees();

        uint256 creatorFeeAmt = notional.mulDiv(creatorFee, SCALE_1E6);
        uncollectedFees += creatorFeeAmt;

        uint256 insuranceFeeAmt = notional.mulDiv(insuranceFee, SCALE_1E6);
        insurance += insuranceFeeAmt;

        uint256 lpFeeAmt = notional.mulDiv(lpFee, SCALE_1E6);
        // TODO: do something with this; can't donate here since there may be no liquidity to donate into

        protocolFeeAmt = notional.mulDiv(protocolFee, SCALE_1E6);
        totalFeeAmt = creatorFeeAmt + lpFeeAmt + insuranceFeeAmt + protocolFeeAmt; 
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

    /// @notice Unlocks the pool manager, passing on a specified action and encoded params
    /// @dev This function can take an invalid action but will revert when UnlockCallback is called
    /// @param action The action number to execute
    /// @param encodedParams The encoded parameters for the action
    /// @return c0Delta The delta of the currency0 balance of the pool
    /// @return c1Delta The delta of the currency1 balance of the pool
    function callUniV4(uint8 action, bytes memory encodedParams) internal returns (int256 c0Delta, int256 c1Delta) {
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
        if (action == MODIFY_LIQUIDITY) balanceDelta = _modifyLiquidity(abi.decode(encodedParams, (ModifyLiquidityParams)));
        else if (action == SWAP) balanceDelta = POOL_MANAGER.swap(poolKey(), abi.decode(encodedParams, (SwapParams)), "");
        else if (action == DONATE) balanceDelta = POOL_MANAGER.donate(poolKey(), 0, abi.decode(encodedParams, (uint256)), "");
        else revert InvalidAction(action);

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

    // liquidityDelta should be positive when adding liquidity and negative when removing
    // TODO: check if i can remove the first call e.g. dont need to collect fees if opening, collected automatically if closing etc
    function _modifyLiquidity(ModifyLiquidityParams memory params) internal returns (BalanceDelta liquidityDelta) {
        int256 liquidityDeltaParam = params.liquidityDelta;
        bool isAdd = liquidityDeltaParam > 0;

        // if removing liquidity, collect fees to account into the overall delta
        params.liquidityDelta = 0;
        BalanceDelta feesAccrued;
        if (!isAdd) (, feesAccrued) = POOL_MANAGER.modifyLiquidity(poolKey(), params, "");

        // set liquidityDelta to liquidityChange and call modifyLiquidity into PoolManager
        params.liquidityDelta = liquidityDeltaParam;
        (liquidityDelta,) = POOL_MANAGER.modifyLiquidity(poolKey(), params, "");

        liquidityDelta = liquidityDelta + feesAccrued;
    }

    function isTickInitialized(int24 tick) internal view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,,,) = StateLibrary.getTickInfo(POOL_MANAGER, POOL_ID, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    function perpDeltaToSwapParams(int256 perpDelta) internal pure returns (SwapParams memory) {
        bool zeroForOne = perpDelta < 0;
        int256 delta = zeroForOne ? -perpDelta : perpDelta;
        uint160 sqrtPriceLimitX96 = zeroForOne ? UNISWAP_MIN_SQRT_PRICE : UNISWAP_MAX_SQRT_PRICE;
        return SwapParams(zeroForOne, delta, sqrtPriceLimitX96);
    }

    function usdDeltaToSwapParams(int256 usdDelta) internal pure returns (SwapParams memory) {
        bool zeroForOne = usdDelta > 0;
        int256 delta = zeroForOne ? usdDelta : -usdDelta;
        uint160 sqrtPriceLimitX96 = zeroForOne ? UNISWAP_MIN_SQRT_PRICE : UNISWAP_MAX_SQRT_PRICE;
        return SwapParams(zeroForOne, delta, sqrtPriceLimitX96);
    }
}
