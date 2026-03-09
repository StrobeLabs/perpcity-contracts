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
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";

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

    uint256 public protocolFee;

    uint256 public emaIndexX96;
    uint256 public emaMarkX96;
    uint256 public lastTouch;

    uint32 lastCumlFundingUpdate; // TODO; replace use with lastTouch
    int256 fundingPerSecondX96;
    int256 cumlFundingX96;
    int256 cumlFundingDivSqrtPX96;
    mapping(int24 => TickInfo) ticks;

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
        IPricing pricing,
        IFunding funding,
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
        PRICING = pricing;
        FUNDING = funding;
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
        if (holder == address(0)) revert InvalidHolder();
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (liquidity == 0) revert LiquidityTooLow();
        if (tickLower < MIN_TICK || tickUpper > MAX_TICK) revert TicksOutOfBounds();

        (, int24 currentTick, uint256 markX96, uint256 indexX96) = startStateAndUpdateCumls();

        posId = nextPosId++;
        
        // check if ticks defining the maker's range are initialized in Uniswap before the liquidity is added
        // if not, initialize them in our funding state using startTick as the current tick
        if (!isTickInitialized(tickLower)) initTick(tickLower, currentTick);
        if (!isTickInitialized(tickUpper)) initTick(tickUpper, currentTick);

        // execute the modify liquidity action using an encoded config & obtain encoded deltas of the tokens moved
        // decode deltas and assign them to the position. They will be negative (or zero) since tokens are sent in
        ModifyLiquidityParams memory uniswapParams = ModifyLiquidityParams(tickLower, tickUpper, liquidity.toInt256(), bytes32(posId));
        (int256 perpDelta, int256 usdDelta) = callUniV4(MODIFY_LIQUIDITY, abi.encode(uniswapParams));

        if (perpDelta.abs() > maxAmt0In || usdDelta.abs() > maxAmt1In) revert MaximumAmountExceeded();
        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        uint256 notional = perpValue(perpDelta, markX96, indexX96) + usdDelta.abs();
        if (notional == 0) revert NotionalTooLow();

        uint256 mr = margin.fullMulDiv(SCALE_1E6, notional);
        (uint24 open, uint24 liq) = MARGIN_RATIOS.makerMarginRatios();
        if (mr < open) revert MarginRatioTooLow();

        updateEmasAndRates(markX96, indexX96);
        (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96) = cumlFundingRanges(tickLower, tickUpper, currentTick);

        positions[posId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liq);
        makerDetails[posId] = MakerDetails(liquidity, tickLower, tickUpper, cumlFundingBelowX96, cumlFundingWithinX96, cumlFundingDivSqrtPWithinX96);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
        _mint(holder, posId);
        emit MakerOpened();
    }

    // TODO: rename unspecifiedAmtLimit
    // TODO: util fee needs to be donated somewhere
    // TODO: use unspecifiedAmtLimit
    function openTaker(address holder, uint256 margin, int256 perpDelta, uint256 unspecifiedAmtLimit) external returns (uint256 posId) {
        if (holder == address(0)) revert InvalidHolder();
        if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (perpDelta == 0) revert ZeroDelta();

        posId = nextPosId++;

        (, int24 startTick, uint256 markX96, uint256 indexX96) = startStateAndUpdateCumls();

        bool long = perpDelta < 0;
        uint160 sqrtPriceLimitX96 = long ? UNISWAP_MAX_SQRT_PRICE : UNISWAP_MIN_SQRT_PRICE;
        SwapParams memory swapParams = SwapParams(!long, perpDelta, sqrtPriceLimitX96);
        (int256 swapPerpDelta, int256 swapUsdDelta) = callUniV4(SWAP, abi.encode(swapParams));

        if (swapPerpDelta == 0 || swapUsdDelta == 0) revert ZeroDelta();
        if (swapPerpDelta != perpDelta) revert InsufficientLiquidityToFill(); // TODO: think about rounding here +/- 1

        uint256 notional = perpValue(swapPerpDelta, markX96, indexX96);
        if (notional == 0) revert NotionalTooLow();

        uint256 mr = margin.fullMulDiv(SCALE_1E6, notional);
        (uint24 open, uint24 liq) = MARGIN_RATIOS.takerMarginRatios();
        if (mr < open) revert MarginRatioTooLow();

        (uint160 newSqrtMarkX96, int24 endTick, uint256 newMarkX96) = getState();

        // TODO: call calc emas (without storing mark ema with old price, and pass that)
        (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(markX96, indexX96, emaMarkX96, emaIndexX96);
        if (newSqrtMarkX96 < sqrtMin || newSqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();

        crossTicks(startTick, endTick, !long);

        // TODO: get utiliztion fee in this call as well (idk if possible, may depend on ois)
        (uint256 totalFeeAmt, uint256 protocolFeeAmt) = calcVolumeFees(notional);

        if (long) longOI += perpDelta.abs().toUint128();
        else shortOI += perpDelta.abs().toUint128();
        
        updateEmasAndRates(newMarkX96, indexX96);

        positions[posId] = Position(margin, swapPerpDelta, swapUsdDelta, cumlFundingX96, liq);
        takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilizationX96);

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin + totalFeeAmt);
        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), protocolFeeAmt);

        _mint(holder, posId);
        emit TakerOpened();
    }

    // liquidity delta should be positive when adding liquidity and negative when removing; 0 to collect fees
    function adjustMaker(uint256 posId, int256 marginDelta, int128 liquidityDelta, uint256 currency0Limit, uint256 currency1Limit) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];
        MakerDetails memory posMakerDetails = makerDetails[posId];
        int24 tickLower = posMakerDetails.tickLower;
        int24 tickUpper = posMakerDetails.tickUpper;

        (uint160 sqrtMarkX96, int24 startTick, uint256 markX96, uint256 indexX96) = startStateAndUpdateCumls();

        // LiquidityConfig memory config = LiquidityConfig(posId, false, tickLower, tickUpper, liquidity, minAmt0Out, minAmt1Out);
        ModifyLiquidityParams memory config = ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));

        (int256 perpDelta, int256 usdDelta) = callUniV4(MODIFY_LIQUIDITY, abi.encode(config));

        // if (perpDelta.abs() < minAmt0Out || usdDelta.abs() < minAmt1Out) revert MinimumAmountInsufficient();

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        // clear ticks that were also cleared in corresponding Uniswap pool (they would no longer be initialized)
        if (!isTickInitialized(tickLower)) clear(tickLower);
        if (!isTickInitialized(tickUpper)) clear(tickUpper);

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

    // TODO: rename unspecifiedAmtLimit
    // TODO: donate util fee somewhere
    function adjustTaker(uint256 posId, int256 marginDelta, int256 perpDelta, uint256 unspecifiedAmtLimit) external {
        if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();

        Position memory pos = positions[posId];
        bool buyingPerps = perpDelta > 0;

        (uint160 sqrtMarkX96, int24 startTick, uint256 markX96, uint256 indexX96) = startStateAndUpdateCumls();

        SwapParams memory swapParams = perpDeltaToSwapParams(perpDelta);
        (int256 swapPerpDelta, int256 swapUsdDelta) = callUniV4(SWAP, abi.encode(swapParams));

        // if long, swapPerpDelta is positive and have to be more than min
        if (swapParams.zeroForOne) if (swapPerpDelta.abs() > unspecifiedAmtLimit) revert MaximumAmountExceeded();
        else if (swapPerpDelta.abs() < unspecifiedAmtLimit) revert MinimumAmountInsufficient();

        uint256 notionalForFees = swapUsdDelta.abs();
        (uint256 totalFeeAmt, uint256 protocolFeeAmt) = calcVolumeFees(notionalForFees);
        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), protocolFeeAmt);

        if (swapPerpDelta == 0 || swapUsdDelta == 0) revert ZeroDelta();
        // TODO: think about rounding here +/- 1
        if (perpDelta != swapPerpDelta) revert InsufficientLiquidityToFill();

        (uint160 newSqrtMarkX96, int24 endTick, uint256 newMarkX96) = getState();

        // TODO: call calc emas (without storing mark ema with old price, and pass that)
        (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(markX96, indexX96, emaMarkX96, emaIndexX96);
        if (newSqrtMarkX96 < sqrtMin || newSqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();

        crossTicks(startTick, endTick, !buyingPerps);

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

    function liquidateMaker(uint256 posId) external {
        Position memory pos = positions[posId];
        MakerDetails memory posMakerDetails = makerDetails[posId];
        int24 tickLower = posMakerDetails.tickLower;
        int24 tickUpper = posMakerDetails.tickUpper;

        (uint160 sqrtMarkX96, int24 startTick, uint256 markX96, uint256 indexX96) = startStateAndUpdateCumls();

        int256 liquidityDelta = -posMakerDetails.liquidity.toInt256();
        // LiquidityConfig memory config = LiquidityConfig(posId, false, tickLower, tickUpper, liquidity, 0, 0);
        ModifyLiquidityParams memory config = ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));

        (int256 perpDelta, int256 usdDelta) = callUniV4(MODIFY_LIQUIDITY, abi.encode(config));

        if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();

        // clear ticks that were also cleared in corresponding Uniswap pool (they would no longer be initialized)
        if (!isTickInitialized(tickLower)) clear(tickLower);
        if (!isTickInitialized(tickUpper)) clear(tickUpper);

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
        (, int24 startTick, uint256 markX96, uint256 indexX96) = startStateAndUpdateCumls();

        Position memory pos = positions[posId];

        // swap enture position perp delta back
        (int256 swapPerpDelta, int256 swapUsdDelta) = callUniV4(SWAP, abi.encode(perpDeltaToSwapParams(-pos.perpDelta)));

        if (swapPerpDelta == 0 || swapUsdDelta == 0) revert ZeroDelta();
        if (pos.perpDelta.abs() != swapPerpDelta.abs()) revert InsufficientLiquidityToFill();
        
        (uint160 newSqrtMarkX96, int24 endTick, uint256 newMarkX96) = getState();

        crossTicks(startTick, endTick, !(pos.perpDelta > 0));
        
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

    function perpValue(int256 perpDelta, uint256 markX96, uint256 indexX96) internal returns (uint256) {
        // call to fairPrice module
        // multiply perpDelta by fair price
        uint256 fairPrice = PRICING.fairPrice(markX96, indexX96, emaMarkX96, emaIndexX96);
        return perpDelta.abs().fullMulDiv(fairPrice, UINT_Q96);
    }

    function poolKey() internal view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, NULL_HOOKS);
    }

    function getState() internal view returns (uint160 sqrtMarkX96, int24 tick, uint256 markX96) {
        (sqrtMarkX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, UINT_Q96);
    }

    function startStateAndUpdateCumls() internal returns (uint160 sqrtMarkX96, int24 tick, uint256 markX96, uint256 indexX96) {
        (sqrtMarkX96, tick, markX96) = getState();
        indexX96 = BEACON.index();

        uint256 dt = block.timestamp - lastTouch;

        lastCumlFundingUpdate = block.timestamp.toUint32();

        // funding accrued is funding per second * number of seconds passed
        int256 fundingAccruedX96 = fundingPerSecondX96 * dt.toInt256();
        cumlFundingX96 += fundingAccruedX96;

        // cumlFundingDivSqrtPX96 update = funding accrued / √markPrice
        cumlFundingDivSqrtPX96 += fullMulDivSigned(fundingAccruedX96, INT_Q96, sqrtMarkX96);
        cumlUtilizationX96 += utilFeePerSecX96.fullMulDiv(dt * markX96, UINT_Q96);
    }

    function updateEmasAndRates(uint256 newMarkX96, uint256 newIndexX96) internal {
        uint256 dt = block.timestamp - lastTouch;

        uint256 _emaMarkX96 = calcEma(emaMarkX96, newMarkX96, dt);
        uint256 _emaIndexX96 = calcEma(emaIndexX96, newIndexX96, dt);
        emaMarkX96 = _emaMarkX96;
        emaIndexX96 = _emaIndexX96;

        int256 fundingPerDayX96 = FUNDING.funding(emaMarkX96, emaIndexX96, emaMarkX96, emaIndexX96);
        // funding per second is (funding per interval / seconds in an interval)
        fundingPerSecondX96 = fundingPerDayX96 / INTERVAL.toInt256();
        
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
        // liquidityDelta should be positive when adding liquidity and negative when removing

        if (action == MODIFY_LIQUIDITY) {
            BalanceDelta feesAccrued;
            ModifyLiquidityParams memory params = abi.decode(encodedParams, (ModifyLiquidityParams));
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

    function perpDeltaToSwapParams(int256 perpDelta) internal pure returns (SwapParams memory) {
        if (perpDelta < 0) return SwapParams(true, -perpDelta, UNISWAP_MIN_SQRT_PRICE);
        else return SwapParams(false, perpDelta, UNISWAP_MAX_SQRT_PRICE);
    }
    // TODO: price impact check helper; it should also chekc against absolute bounds in consts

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
    function cumlFundingRanges(int24 lowerTick, int24 upperTick, int24 currentTick)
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
            cumlFundingRanges(tickLower, tickUpper, currentTick);

        // Calculating funding below the maker's range:
        // get the amount of perps held by the maker when price is below the maker's range. Recall that makers sell off
        // usd and buy perps for downward price moves, so they hold their max perp amount when price is below the range
        uint256 perpAmtBelow = LiquidityAmounts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, liquidity);

        // calculate funding accrued per perp held while price was below the range since entry and multiply by the
        // number of perps held by this position when price is below range
        int256 deltaCumlFundingBelowX96 = cumlFundingBelowX96 - entryCumlFundingBelowX96;
        int256 fundingBelow = fullMulDivSigned(perpAmtBelow.toInt256(), deltaCumlFundingBelowX96, UINT_Q96);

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
        int256 fundingWithin = fullMulDivSigned(liquidity.toInt256(), rangeComponentX96, UINT_Q96);

        return fundingBelow + fundingWithin;
    }

    /// @notice Calculates the funding payment of an open maker or taker position
    /// @dev This should be called after updateCumlFunding() to account for the time passed since the last update. If
    /// `payment` is positive, then that amount is paid by the holder. If negative, that amount is sent to the holder.
    function payment(int256 entryPerpDelta, int256 entryCumlFundingX96, uint128 liquidity, int24 currentTick, int24 tickLower, int24 tickUpper, int256 entryCumlFundingBelowX96, int256 entryCumlFundingDivSqrtPWithinX96, int256 entryCumlFundingWithinX96) internal view returns (int256) {
        // the base funding payment is the position size * funding accrued per perp since entry. Perp delta is negative
        // if short, so payment's signage is corrected. Maker perp delta will always be <=0 since perps are sent in
        int256 funding = fullMulDivSigned(entryPerpDelta, cumlFundingX96 - entryCumlFundingX96, UINT_Q96);
        // if maker, we calculate funding using the amount of perps sent / received over time as position size
        // i.e. (funding for a maker's remaining inventory over time - funding for starting inventory (payment is <= 0))
        if (liquidity > 0) funding += makerInventoryFunding(tickLower, tickUpper, currentTick, liquidity, entryCumlFundingBelowX96, entryCumlFundingDivSqrtPWithinX96, entryCumlFundingWithinX96);
        return funding;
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
            int24 compressed = compress(tick, TICK_SPACING);

            if (lte) {
                (int16 wordPos, uint8 bitPos) = position(compressed);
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
                (int16 wordPos, uint8 bitPos) = position(++compressed);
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

    function compress(int24 tick, int24 tickSpacing) internal pure returns (int24 compressed) {
        // compressed = tick / tickSpacing;
        // if (tick < 0 && tick % tickSpacing != 0) compressed--;
        assembly ("memory-safe") {
            tick := signextend(2, tick)
            tickSpacing := signextend(2, tickSpacing)
            compressed := sub(
                sdiv(tick, tickSpacing),
                // if (tick < 0 && tick % tickSpacing != 0) then tick % tickSpacing < 0, vice versa
                slt(smod(tick, tickSpacing), 0)
            )
        }
    }

    /// @notice Computes the position in the mapping where the initialized bit for a tick lives
    /// @param tick The tick for which to compute the position
    /// @return wordPos The key in the mapping containing the word in which the bit is stored
    /// @return bitPos The bit position in the word where the flag is stored
    function position(int24 tick) internal pure returns (int16 wordPos, uint8 bitPos) {
        assembly ("memory-safe") {
            // signed arithmetic shift right
            wordPos := sar(8, signextend(2, tick))
            bitPos := and(tick, 0xff)
        }
    }
}
