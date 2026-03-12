// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {IPerp} from "./interfaces/IPerp.sol";
// import {IFees} from "./interfaces/modules/IFees.sol";
// import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
// import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
// import "./libraries/Constants.sol";
// import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
// import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
// import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
// import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
// import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
// import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
// import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
// import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
// import {ERC721} from "@solady/src/tokens/ERC721.sol";
// import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
// import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
// import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
// import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
// import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
// import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
// import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
// import {IPricing} from "./interfaces/modules/IPricing.sol";
// import {IFunding} from "./interfaces/modules/IFunding.sol";
// import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";

// // TODO implemented: taker helper extraction
// // TODO implemented: close taker helper
// // TODO implemented: close maker helper
// // TODO unimplemented: rounding concerns
// // TODO unimplemented: 0-notional special casing in all new MR checks
// // TODO unimplemented: remove maker fees from notional deltas
// // TODO unimplemented: use balance deltas instead of both deltas
// // TODO unimplemented: change per-second values to per-day storage
// // TODO implemented in part: clearer helper naming
// // TODO implemented: skip margin token transfer when marginDelta == 0
// // TODO unimplemented: liquidation fee treatment in MR checks
// // TODO implemented in part: clearer mark/index naming locally
// // TODO implemented in part: clearer maker debt/liquidity helper paths
// // TODO unimplemented: restrict margin withdrawal by min open margin

// contract PerpNew is IPerp, IUnlockCallback, ERC721 {
//     using FixedPointMathLib for *;
//     using SafeCastLib for *;

//     struct MakerAccounting {
//         int128 netLiquidity;
//         int256 netPerpDelta;
//         int256 netUsdDelta;
//         int256 notional;
//         int256 pnl;
//         int256 funding;
//         int256 equity;
//     }

//     struct FundingRange {
//         int256 belowX96;
//         int256 withinX96;
//         int256 divSqrtPWithinX96;
//     }

//     IPerpFactory public immutable PERP_FACTORY;
//     IBeacon public immutable BEACON;
//     IPricing public immutable PRICING;
//     IFunding public immutable FUNDING;
//     IFees public immutable FEES;
//     IMarginRatios public immutable MARGIN_RATIOS;
//     IPriceImpact public immutable PRICE_IMPACT;
//     uint32 public immutable EMA_WINDOW;
//     Currency public immutable CURRENCY_0;
//     Currency public immutable CURRENCY_1;
//     PoolId public immutable POOL_ID;

//     address public feeController;
//     uint256 public uncollectedFees;

//     uint256 public nextPosId = 1;
//     mapping(uint256 => Position) public positions;
//     mapping(uint256 => MakerDetails) public makerDetails;
//     mapping(uint256 => TakerDetails) public takerDetails;

//     uint256 public emaIndexX96;
//     uint256 public emaMarkX96;
//     uint256 public lastTouch;

//     int256 public fundingPerSecondX96;
//     int256 public cumlFundingX96;
//     int256 public cumlFundingDivSqrtPX96;
//     mapping(int24 => TickInfo) public ticks;

//     uint256 public cumlBadDebtX96;

//     uint256 public insurance;

//     uint256 public longOI;
//     uint256 public shortOI;

//     uint256 public cumlUtilFeesX96;
//     uint256 public utilFeePerSecX96;

//     string private _name;
//     string private _symbol;

//     constructor(
//         IPerpFactory perpFactory,
//         IBeacon beacon,
//         IPricing pricing,
//         IFunding funding,
//         IFees fees,
//         IMarginRatios marginRatios,
//         IPriceImpact priceImpact,
//         uint24 emaWindow,
//         address feeController_,
//         string memory name_,
//         string memory symbol_,
//         uint256 beaconIndexX96,
//         PoolKey memory poolKey_
//     ) {
//         PERP_FACTORY = perpFactory;
//         BEACON = beacon;
//         PRICING = pricing;
//         FUNDING = funding;
//         FEES = fees;
//         MARGIN_RATIOS = marginRatios;
//         PRICE_IMPACT = priceImpact;
//         EMA_WINDOW = emaWindow;
//         feeController = feeController_;
//         _name = name_;
//         _symbol = symbol_;

//         emaMarkX96 = beaconIndexX96;
//         emaIndexX96 = beaconIndexX96;

//         (CURRENCY_0, CURRENCY_1) = (poolKey_.currency0, poolKey_.currency1);
//         POOL_ID = poolKey_.toId();

//         lastTouch = block.timestamp;
//     }

//     function setFeeController(address feeController_) external {
//         _requireFeeController();
//         feeController = feeController_;
//     }

//     function collectFees(address recipient) external {
//         _requireFeeController();
//         SafeTransferLib.safeTransfer(USDC, recipient, uncollectedFees);
//         uncollectedFees = 0;
//     }

//     function openMaker(address holder, uint128 margin, uint128 liquidity, int24 tickLower, int24 tickUpper, uint256 maxAmt0In, uint256 maxAmt1In)
//         external
//         returns (uint256 posId)
//     {
//         _requireHolder(holder);
//         if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
//         if (liquidity == 0) revert LiquidityTooLow();
//         if (tickLower < MIN_TICK || tickUpper > MAX_TICK) revert TicksOutOfBounds();

//         Snapshot memory snap = accrue();

//         posId = nextPosId++;
//         _mint(holder, posId);

//         _initTickIfNeeded(tickLower, snap.tick);
//         _initTickIfNeeded(tickUpper, snap.tick);

//         (int256 perpDelta, int256 usdDelta) =
//             callUni(MODIFY_LIQUIDITY, abi.encode(LiqParams(tickLower, tickUpper, liquidity.toInt256(), bytes32(posId))));

//         _requireNonZeroDeltas(perpDelta, usdDelta);
//         if (perpDelta.abs() > maxAmt0In || usdDelta.abs() > maxAmt1In) revert MaximumAmountExceeded();

//         uint256 notional = perpValue(perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96) + usdDelta.abs();
//         if (notional == 0) revert NotionalTooLow();

//         (uint24 initMr, uint24 liquidationMr) = MARGIN_RATIOS.makerMarginRatios();
//         if (margin.fullMulDiv(SCALE_1E6, notional) < initMr) revert MarginRatioTooLow();

//         refreshRates(snap.markX96, snap.indexX96);

//         FundingRange memory range = _cumlFundingRange(tickLower, tickUpper, snap.tick);
//         positions[posId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liquidationMr);
//         makerDetails[posId] = MakerDetails(liquidity, tickLower, tickUpper, range.belowX96, range.withinX96, range.divSqrtPWithinX96);

//         SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
//         emit MakerOpened();
//     }

//     function adjustMaker(uint256 posId, int256 marginDelta, int128 liquidityDelta, uint256 amt0Limit, uint256 amt1Limit) external {
//         address holder = _requireApprovedOrOwner(posId);
//         Position memory pos = positions[posId];
//         MakerDetails memory maker = makerDetails[posId];
//         Snapshot memory snap = accrue();

//         (int256 perpDelta, int256 usdDelta) =
//             callUni(MODIFY_LIQUIDITY, abi.encode(LiqParams(maker.tickLower, maker.tickUpper, liquidityDelta, bytes32(posId))));
//         _requireNonZeroDeltas(perpDelta, usdDelta);
//         _checkLiquidityDeltaBounds(liquidityDelta, perpDelta, usdDelta, amt0Limit, amt1Limit);

//         MakerAccounting memory acc = _makerAccounting(pos, maker, snap, marginDelta, liquidityDelta, perpDelta, usdDelta);
//         if (acc.equity < 0) revert NegativePositionEquity();

//         uint256 mr = acc.equity.toUint256().fullMulDiv(SCALE_1E6, acc.notional.toUint256());
//         if (mr != 0 && mr < pos.liqMarginRatio) revert MarginRatioTooLow();

//         if (acc.netLiquidity != 0) {
//             _storeMaker(posId, pos.liqMarginRatio, acc, maker, snap.tick);
//         } else {
//             _finalizeMakerWithoutLiquidity(posId, holder, maker, acc);
//         }

//         refreshRates(snap.markX96, snap.indexX96);
//         _settleMargin(msg.sender, holder, marginDelta);
//     }

//     function openTaker(address holder, uint128 margin, int256 perpDelta, uint256 amt1Limit) external returns (uint256 posId) {
//         _requireHolder(holder);
//         if (margin < MIN_OPENING_MARGIN) revert MarginTooLow();
//         if (perpDelta == 0) revert ZeroDelta();

//         posId = nextPosId++;
//         _mint(holder, posId);

//         Snapshot memory snap = accrue();
//         SwapResult memory sr = takerSwap(perpDelta, snap);

//         _checkSwapLimit(perpDelta > 0, sr.usdDelta, amt1Limit);
//         _moveOpenInterest(0, perpDelta);

//         (uint24 initMr, uint24 liquidationMr) = MARGIN_RATIOS.takerMarginRatios();
//         if (margin.fullMulDiv(SCALE_1E6, sr.perpValue) < initMr) revert MarginRatioTooLow();

//         refreshRates(sr.markX96, snap.indexX96);

//         positions[posId] = Position(margin, perpDelta, sr.usdDelta, cumlFundingX96, liquidationMr);
//         takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilFeesX96);

//         SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin + sr.totalFeeAmt);
//         SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);
//         emit TakerOpened();
//     }

//     function adjustTaker(uint256 posId, int256 marginDelta, int256 perpDelta, uint256 amt1Limit) external {
//         address holder = _requireApprovedOrOwner(posId);
//         Position memory pos = positions[posId];

//         Snapshot memory snap = accrue();
//         SwapResult memory sr = takerSwap(perpDelta, snap);
//         _checkSwapLimit(perpDelta > 0, sr.usdDelta, amt1Limit);
//         _moveOpenInterest(pos.perpDelta, perpDelta);

//         int256 netPerpDelta = pos.perpDelta + perpDelta;
//         int256 equity =
//             pos.margin.toInt256() + pos.usdDelta + sr.usdDelta - takerFeesAccrued(pos, takerDetails[posId]) - int256(sr.totalFeeAmt) + marginDelta;
//         if (equity < 0) revert NegativePositionEquity();

//         refreshRates(sr.markX96, snap.indexX96);
//         SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);

//         uint256 mr = equity.toUint256().fullMulDiv(SCALE_1E6, sr.perpValue);
//         if (mr != 0 && mr < pos.liqMarginRatio) revert MarginRatioTooLow();

//         if (netPerpDelta != 0) {
//             _storeTaker(posId, equity.toUint256().toUint128(), netPerpDelta, 0, pos.liqMarginRatio);
//             emit TakerAdjusted();
//         } else {
//             _closeTaker(posId, holder, equity.toUint256());
//             emit TakerClosed();
//         }

//         _settleMargin(msg.sender, holder, marginDelta);
//     }

//     function liquidateMaker(uint256 posId) external {
//         address holder = ownerOf(posId);
//         Position memory pos = positions[posId];
//         MakerDetails memory maker = makerDetails[posId];
//         Snapshot memory snap = accrue();

//         uint256 notionalBefore = perpValue(pos.perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96) + pos.usdDelta.abs();
//         (int256 perpDelta, int256 usdDelta) =
//             callUni(MODIFY_LIQUIDITY, abi.encode(LiqParams(maker.tickLower, maker.tickUpper, -maker.liquidity.toInt256(), bytes32(posId))));
//         _requireNonZeroDeltas(perpDelta, usdDelta);

//         _clearTickIfUnused(maker.tickLower);
//         _clearTickIfUnused(maker.tickUpper);

//         MakerAccounting memory acc = _makerAccounting(pos, maker, snap, 0, -maker.liquidity.toInt128(), perpDelta, usdDelta);
//         uint256 liquidationFeeAmt = acc.notional.toUint256().fullMulDiv(FEES.liqFee(), SCALE_1E6);
//         acc.equity -= liquidationFeeAmt.toInt256();

//         uint256 mr = acc.equity.toUint256().fullMulDiv(SCALE_1E6, notionalBefore);
//         if (mr > pos.liqMarginRatio) revert NotLiquidatable();

//         if (acc.netPerpDelta != 0) {
//             _convertMakerToTaker(posId, acc);
//         } else {
//             _closeMaker(posId, holder, acc);
//         }

//         if (acc.equity < 0) socializeBadDebt(acc.equity.abs());
//         delete makerDetails[posId];

//         refreshRates(snap.markX96, snap.indexX96);
//         SafeTransferLib.safeTransfer(USDC, msg.sender, liquidationFeeAmt);
//     }

//     function liquidateTaker(uint256 posId) external {
//         address holder = ownerOf(posId);
//         Position memory pos = positions[posId];
//         Snapshot memory snap = accrue();

//         uint256 notionalBefore = perpValue(pos.perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);
//         SwapResult memory sr = takerSwap(-pos.perpDelta, snap);

//         _moveOpenInterest(pos.perpDelta, -pos.perpDelta);
//         refreshRates(sr.markX96, snap.indexX96);

//         int256 equity = pos.margin.toInt256() + pos.usdDelta + sr.usdDelta - takerFeesAccrued(pos, takerDetails[posId]) - int256(sr.totalFeeAmt);
//         uint256 liquidationFeeAmt = sr.perpValue.fullMulDiv(FEES.liqFee(), SCALE_1E6);
//         equity -= int256(liquidationFeeAmt);

//         if (equity < 0) socializeBadDebt(equity.abs());
//         SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);

//         uint256 mr = equity.toUint256().fullMulDiv(SCALE_1E6, notionalBefore);
//         if (mr < pos.liqMarginRatio) revert MarginRatioTooLow();

//         _closeTaker(posId, holder, equity.toUint256());
//         SafeTransferLib.safeTransfer(USDC, msg.sender, liquidationFeeAmt);
//         emit TakerClosed();
//     }

//     function takerSwap(int256 perpDelta, Snapshot memory snap) internal returns (SwapResult memory sr) {
//         bool zeroForOne = perpDelta < 0;
//         uint160 sqrtPriceLimitX96 = zeroForOne ? UNISWAP_MIN_SQRT_PRICE : UNISWAP_MAX_SQRT_PRICE;
//         (sr.perpDelta, sr.usdDelta) = callUni(SWAP, abi.encode(SwapParams(zeroForOne, perpDelta, sqrtPriceLimitX96)));

//         if (sr.perpDelta == 0 || sr.usdDelta == 0) revert ZeroDelta();
//         if (sr.perpDelta != perpDelta) revert InsufficientLiquidityToFill();

//         int24 tick;
//         uint160 sqrtMarkX96;
//         (tick, sqrtMarkX96, sr.markX96) = getState();
//         crossTicks(snap.tick, tick, zeroForOne);

//         (uint256 sqrtMin, uint256 sqrtMax) = PRICE_IMPACT.sqrtPriceBounds(snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);
//         if (sqrtMarkX96 < sqrtMin || sqrtMarkX96 > sqrtMax) revert PriceImpactTooHigh();
//         if (sqrtMarkX96 < MIN_SQRT_PRICE_X96 || sqrtMarkX96 > MAX_SQRT_PRICE_X96) revert PriceImpactTooHigh();

//         sr.perpValue = perpValue(sr.perpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96);
//         if (sr.perpValue == 0) revert NotionalTooLow();

//         uint256 volume = sr.usdDelta.abs();
//         (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees();

//         uint256 creatorFeeAmt = volume.mulDiv(creatorFee, SCALE_1E6);
//         uint256 insuranceFeeAmt = volume.mulDiv(insuranceFee, SCALE_1E6);
//         uint256 lpFeeAmt = volume.mulDiv(lpFee, SCALE_1E6);

//         uncollectedFees += creatorFeeAmt;
//         insurance += insuranceFeeAmt;
//         callUni(DONATE, abi.encode(lpFeeAmt));

//         sr.protocolFeeAmt = volume.mulDiv(PERP_FACTORY.protocolFee(), SCALE_1E6);
//         sr.totalFeeAmt = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + sr.protocolFeeAmt;
//     }

//     function socializeBadDebt(uint256 badDebt) internal {
//         if (badDebt <= insurance) {
//             insurance -= badDebt;
//         } else {
//             badDebt -= insurance;
//             insurance = 0;
//         }
//         cumlBadDebtX96 += badDebt.fullMulDiv(Q96, longOI + shortOI);
//     }

//     function takerFeesAccrued(Position memory pos, TakerDetails memory details) internal view returns (int256) {
//         int256 funding = fullMulDivSigned(pos.perpDelta, cumlFundingX96 - pos.lastCumlFundingX96, Q96);
//         uint256 utilizationFee = (cumlUtilFeesX96 - details.lastCumlUtilFeesX96).fullMulDiv(pos.perpDelta.abs(), Q96);
//         uint256 socializedBadDebt = (cumlBadDebtX96 - details.lastCumlBadDebtX96).mulDiv(pos.perpDelta.abs(), Q96);
//         return funding + utilizationFee.toInt256() + socializedBadDebt.toInt256();
//     }

//     function perpValue(int256 perpDelta, uint256 markX96, uint256 indexX96, uint256 emaMarkX96_, uint256 emaIndexX96_) internal view returns (uint256) {
//         return perpDelta.abs().fullMulDiv(PRICING.fairPrice(markX96, indexX96, emaMarkX96_, emaIndexX96_), Q96);
//     }

//     function liquidityValue(MakerDetails memory maker, uint160 sqrtMarkX96, uint256 markX96, uint256 indexX96, uint256 emaMarkX96_, uint256 emaIndexX96_)
//         internal
//         view
//         returns (uint256)
//     {
//         uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(maker.tickLower);
//         uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(maker.tickUpper);
//         (uint256 perps, uint256 usd) = LiquidityAmounts.getAmountsForLiquidity(sqrtMarkX96, sqrtLowerX96, sqrtUpperX96, maker.liquidity);
//         return perpValue(perps.toInt256(), markX96, indexX96, emaMarkX96_, emaIndexX96_) + usd;
//     }

//     function poolKey() internal view returns (PoolKey memory) {
//         return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, NULL_HOOKS);
//     }

//     function getState() internal view returns (int24 tick, uint160 sqrtMarkX96, uint256 markX96) {
//         (sqrtMarkX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
//         markX96 = sqrtMarkX96.fullMulDiv(sqrtMarkX96, Q96);
//     }

//     function accrue() internal returns (Snapshot memory snap) {
//         (snap.tick, snap.sqrtMarkX96, snap.markX96) = getState();
//         snap.indexX96 = BEACON.index();

//         uint256 dt = block.timestamp - lastTouch;
//         int256 fundingAccruedX96 = fundingPerSecondX96 * dt.toInt256();
//         cumlFundingX96 += fundingAccruedX96;
//         cumlFundingDivSqrtPX96 += fullMulDivSigned(fundingAccruedX96, INT_Q96, snap.sqrtMarkX96);
//         cumlUtilFeesX96 += utilFeePerSecX96.fullMulDiv(dt * snap.markX96, Q96);
//         (snap.emaMarkX96, snap.emaIndexX96) = emas(snap.markX96, snap.indexX96, dt);
//     }

//     function refreshRates(uint256 newMarkX96, uint256 newIndexX96) internal {
//         uint256 dt = block.timestamp - lastTouch;
//         lastTouch = block.timestamp;

//         (emaMarkX96, emaIndexX96) = emas(newMarkX96, newIndexX96, dt);
//         fundingPerSecondX96 = FUNDING.funding(emaMarkX96, emaIndexX96, emaMarkX96, emaIndexX96) / INTERVAL.toInt256();
//         utilFeePerSecX96 = FEES.utilFee().fullMulDiv(Q96, INTERVAL * SCALE_1E6);
//     }

//     function emas(uint256 markObsX96, uint256 indexObsX96, uint256 dt) public view returns (uint256 markEmaX96, uint256 indexEmaX96) {
//         if (dt == 0) return (emaMarkX96, emaIndexX96);

//         uint256 alpha = (-dt.divWad(EMA_WINDOW).toInt256()).expWad().toUint256();
//         markEmaX96 = (emaMarkX96 * alpha + markObsX96 * (WAD - alpha)) / WAD;
//         indexEmaX96 = (emaIndexX96 * alpha + indexObsX96 * (WAD - alpha)) / WAD;
//     }

//     function name() public view override returns (string memory) {
//         return _name;
//     }

//     function symbol() public view override returns (string memory) {
//         return _symbol;
//     }

//     function tokenURI(uint256) public pure override returns (string memory) {
//         return "";
//     }

//     function callUni(uint8 action, bytes memory encodedParams) internal returns (int256 c0Delta, int256 c1Delta) {
//         (c0Delta, c1Delta) = abi.decode(POOL_MANAGER.unlock(abi.encode(action, encodedParams)), (int256, int256));
//     }

//     function unlockCallback(bytes calldata data) external returns (bytes memory encodedDelta) {
//         if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();

//         (uint8 action, bytes memory encodedParams) = abi.decode(data, (uint8, bytes));
//         BalanceDelta balanceDelta;

//         if (action == MODIFY_LIQUIDITY) {
//             BalanceDelta feesAccrued;
//             (balanceDelta, feesAccrued) = POOL_MANAGER.modifyLiquidity(poolKey(), abi.decode(encodedParams, (LiqParams)), "");
//             balanceDelta = balanceDelta + feesAccrued;
//         } else if (action == SWAP) {
//             balanceDelta = POOL_MANAGER.swap(poolKey(), abi.decode(encodedParams, (SwapParams)), "");
//         } else if (action == DONATE) {
//             balanceDelta = POOL_MANAGER.donate(poolKey(), 0, abi.decode(encodedParams, (uint256)), "");
//         }

//         int256 currency0Delta = balanceDelta.amount0();
//         int256 currency1Delta = balanceDelta.amount1();

//         _settlePoolDelta(CURRENCY_0, currency0Delta);
//         _settlePoolDelta(CURRENCY_1, currency1Delta);
//         return abi.encode(currency0Delta, currency1Delta);
//     }

//     function isTickInitialized(int24 tick) internal view returns (bool) {
//         (uint128 liquidityGross,,,) = StateLibrary.getTickInfo(POOL_MANAGER, POOL_ID, tick);
//         return liquidityGross > 0;
//     }

//     function initTick(int24 tick, int24 currentTick) internal {
//         if (tick <= currentTick) {
//             ticks[tick].cumlFundingOppX96 = cumlFundingX96;
//             ticks[tick].cumlFundingDivSqrtPOppX96 = cumlFundingDivSqrtPX96;
//         }
//     }

//     function crossTicks(int24 startingTick, int24 endingTick, bool zeroForOne) internal {
//         int24 tick = zeroForOne ? startingTick - 1 : startingTick;
//         bool initialized;

//         while (true) {
//             (tick, initialized) = nextInitializedTickWithinOneWord(tick, zeroForOne);
//             if (zeroForOne ? tick < endingTick : tick > endingTick) break;

//             if (initialized) {
//                 TickInfo storage tickInfo = ticks[tick];
//                 tickInfo.cumlFundingOppX96 = cumlFundingX96 - tickInfo.cumlFundingOppX96;
//                 tickInfo.cumlFundingDivSqrtPOppX96 = cumlFundingDivSqrtPX96 - tickInfo.cumlFundingDivSqrtPOppX96;
//             }

//             if (zeroForOne) tick--;
//         }
//     }

//     function clear(int24 tick) internal {
//         delete ticks[tick];
//     }

//     function cumlFunding(int24 lowerTick, int24 upperTick, int24 currentTick)
//         internal
//         view
//         returns (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96)
//     {
//         FundingRange memory lower = _tickGrowthBelow(ticks[lowerTick], lowerTick, currentTick);
//         FundingRange memory upper = _tickGrowthBelow(ticks[upperTick], upperTick, currentTick);

//         cumlFundingBelowX96 = lower.belowX96;
//         cumlFundingWithinX96 = upper.belowX96 - lower.belowX96;
//         cumlFundingDivSqrtPWithinX96 = upper.divSqrtPWithinX96 - lower.divSqrtPWithinX96;
//     }

//     function makerInventoryFunding(
//         int24 tickLower,
//         int24 tickUpper,
//         int24 currentTick,
//         uint128 liquidity,
//         int256 entryCumlFundingBelowX96,
//         int256 entryCumlFundingDivSqrtPWithinX96,
//         int256 entryCumlFundingWithinX96
//     ) internal view returns (int256) {
//         FundingRange memory range = _cumlFundingRange(tickLower, tickUpper, currentTick);
//         uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
//         uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

//         uint256 perpAmtBelow = LiquidityAmounts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, liquidity);
//         int256 fundingBelow = fullMulDivSigned(perpAmtBelow.toInt256(), range.belowX96 - entryCumlFundingBelowX96, Q96);

//         int256 fundingDivSqrtMarkX96 = range.divSqrtPWithinX96 - entryCumlFundingDivSqrtPWithinX96;
//         int256 fundingDivSqrtUpperX96 = fullMulDivSigned(range.withinX96 - entryCumlFundingWithinX96, INT_Q96, sqrtUpperX96);
//         int256 rangeComponentX96 = fundingDivSqrtMarkX96 - fundingDivSqrtUpperX96;
//         int256 fundingWithin = fullMulDivSigned(liquidity.toInt256(), rangeComponentX96, Q96);

//         return fundingBelow + fundingWithin;
//     }

//     function makerFeesAccrued(Position memory pos, MakerDetails memory maker, int24 currentTick) internal view returns (int256) {
//         int256 baseFunding = fullMulDivSigned(pos.perpDelta, cumlFundingX96 - pos.lastCumlFundingX96, Q96);
//         int256 inventoryFunding = makerInventoryFunding(
//             maker.tickLower,
//             maker.tickUpper,
//             currentTick,
//             maker.liquidity,
//             maker.lastCumlFundingBelowX96,
//             maker.lastCumlFundingDivSqrtPWithinX96,
//             maker.lastCumlFundingWithinX96
//         );
//         return -baseFunding - inventoryFunding;
//     }

//     function fullMulDivSigned(int256 a, int256 b, uint256 denominator) internal pure returns (int256 result) {
//         uint256 unsignedA = FixedPointMathLib.abs(a);
//         uint256 unsignedB = FixedPointMathLib.abs(b);
//         bool negative = (a < 0 && b > 0) || (a > 0 && b < 0);
//         uint256 unsignedResult = FixedPointMathLib.fullMulDiv(unsignedA, unsignedB, denominator);
//         return negative ? -SafeCastLib.toInt256(unsignedResult) : SafeCastLib.toInt256(unsignedResult);
//     }

//     function nextInitializedTickWithinOneWord(int24 tick, bool lte) internal view returns (int24 next, bool initialized) {
//         unchecked {
//             int24 compressed = TickBitmap.compress(tick, TICK_SPACING);

//             if (lte) {
//                 (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
//                 uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
//                 uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, POOL_ID, wordPos) & mask;
//                 initialized = masked != 0;
//                 next = initialized
//                     ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * TICK_SPACING
//                     : (compressed - int24(uint24(bitPos))) * TICK_SPACING;
//             } else {
//                 (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
//                 uint256 mask = ~((1 << bitPos) - 1);
//                 uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, POOL_ID, wordPos) & mask;
//                 initialized = masked != 0;
//                 next = initialized
//                     ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * TICK_SPACING
//                     : (compressed + int24(uint24(type(uint8).max - bitPos))) * TICK_SPACING;
//             }
//         }
//     }

//     function _requireFeeController() internal view {
//         if (msg.sender != feeController) revert CallerNotFeeController();
//     }

//     function _requireHolder(address holder) internal pure {
//         if (holder == address(0)) revert InvalidHolder();
//     }

//     function _requireApprovedOrOwner(uint256 posId) internal view returns (address holder) {
//         if (!_isApprovedOrOwner(msg.sender, posId)) revert UnauthorizedCaller();
//         holder = ownerOf(posId);
//     }

//     function _requireNonZeroDeltas(int256 perpDelta, int256 usdDelta) internal pure {
//         if (perpDelta == 0 && usdDelta == 0) revert ZeroDelta();
//     }

//     function _checkLiquidityDeltaBounds(int128 liquidityDelta, int256 perpDelta, int256 usdDelta, uint256 amt0Limit, uint256 amt1Limit) internal pure {
//         if (liquidityDelta > 0) {
//             if (perpDelta.abs() > amt0Limit || usdDelta.abs() > amt1Limit) revert MaximumAmountExceeded();
//         } else if (liquidityDelta < 0) {
//             if (perpDelta.abs() < amt0Limit || usdDelta.abs() < amt1Limit) revert MinimumAmountInsufficient();
//         }
//     }

//     function _checkSwapLimit(bool isLong, int256 usdDelta, uint256 amt1Limit) internal pure {
//         if (isLong) {
//             if (usdDelta.abs() > amt1Limit) revert MaximumAmountExceeded();
//         } else if (usdDelta.abs() < amt1Limit) {
//             revert MinimumAmountInsufficient();
//         }
//     }

//     function _settleMargin(address payer, address recipient, int256 marginDelta) internal {
//         if (marginDelta > 0) {
//             SafeTransferLib.safeTransferFrom(USDC, payer, address(this), uint256(marginDelta));
//         } else if (marginDelta < 0) {
//             SafeTransferLib.safeTransfer(USDC, recipient, uint256(-marginDelta));
//         }
//     }

//     function _settlePoolDelta(Currency currency, int256 delta) internal {
//         if (delta > 0) POOL_MANAGER.mint(address(this), currency.toId(), delta.toUint256());
//         else if (delta < 0) POOL_MANAGER.burn(address(this), currency.toId(), (-delta).toUint256());
//     }

//     function _initTickIfNeeded(int24 tick, int24 currentTick) internal {
//         if (!isTickInitialized(tick)) initTick(tick, currentTick);
//     }

//     function _clearTickIfUnused(int24 tick) internal {
//         if (!isTickInitialized(tick)) clear(tick);
//     }

//     function _moveOpenInterest(int256 oldPerpDelta, int256 perpDeltaChange) internal {
//         if (oldPerpDelta > 0) longOI -= oldPerpDelta.abs();
//         else if (oldPerpDelta < 0) shortOI -= oldPerpDelta.abs();

//         int256 newPerpDelta = oldPerpDelta + perpDeltaChange;
//         if (newPerpDelta > 0) longOI += newPerpDelta.abs();
//         else if (newPerpDelta < 0) shortOI += newPerpDelta.abs();
//     }

//     function _cumlFundingRange(int24 lowerTick, int24 upperTick, int24 currentTick) internal view returns (FundingRange memory range) {
//         (range.belowX96, range.withinX96, range.divSqrtPWithinX96) = cumlFunding(lowerTick, upperTick, currentTick);
//     }

//     function _tickGrowthBelow(TickInfo storage tickInfo, int24 tick, int24 currentTick) internal view returns (FundingRange memory range) {
//         if (currentTick >= tick) {
//             range.belowX96 = tickInfo.cumlFundingOppX96;
//             range.divSqrtPWithinX96 = tickInfo.cumlFundingDivSqrtPOppX96;
//         } else {
//             range.belowX96 = cumlFundingX96 - tickInfo.cumlFundingOppX96;
//             range.divSqrtPWithinX96 = cumlFundingDivSqrtPX96 - tickInfo.cumlFundingDivSqrtPOppX96;
//         }
//     }

//     function _makerAccounting(
//         Position memory pos,
//         MakerDetails memory maker,
//         Snapshot memory snap,
//         int256 marginDelta,
//         int128 liquidityDelta,
//         int256 perpDelta,
//         int256 usdDelta
//     ) internal view returns (MakerAccounting memory acc) {
//         acc.netLiquidity = maker.liquidity.toInt128() + liquidityDelta;
//         acc.netPerpDelta = pos.perpDelta + perpDelta;
//         acc.netUsdDelta = pos.usdDelta + usdDelta;

//         int256 perpMarkValue = perpValue(acc.netPerpDelta, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96).toInt256();
//         acc.notional = (acc.netPerpDelta > 0 ? perpMarkValue : -perpMarkValue) + acc.netUsdDelta;
//         acc.pnl =
//             liquidityValue(maker, snap.sqrtMarkX96, snap.markX96, snap.indexX96, snap.emaMarkX96, snap.emaIndexX96).toInt256() - acc.notional;
//         acc.funding = makerFeesAccrued(pos, maker, snap.tick);
//         acc.equity = pos.margin.toInt256() + marginDelta + acc.pnl - acc.funding;
//     }

//     function _storeMaker(uint256 posId, uint24 liqMarginRatio, MakerAccounting memory acc, MakerDetails memory maker, int24 currentTick) internal {
//         positions[posId] = Position((acc.equity - acc.pnl).toUint256().toUint128(), acc.netPerpDelta, acc.netUsdDelta, cumlFundingX96, liqMarginRatio);
//         FundingRange memory range = _cumlFundingRange(maker.tickLower, maker.tickUpper, currentTick);
//         makerDetails[posId] = MakerDetails(
//             acc.netLiquidity.toUint256().toUint128(),
//             maker.tickLower,
//             maker.tickUpper,
//             range.belowX96,
//             range.withinX96,
//             range.divSqrtPWithinX96
//         );
//     }

//     function _storeTaker(uint256 posId, uint128 margin, int256 perpDelta, int256 usdDelta, uint24 liqMarginRatio) internal {
//         positions[posId] = Position(margin, perpDelta, usdDelta, cumlFundingX96, liqMarginRatio);
//         takerDetails[posId] = TakerDetails(cumlBadDebtX96, cumlUtilFeesX96);
//     }

//     function _convertMakerToTaker(uint256 posId, MakerAccounting memory acc) internal {
//         (, uint24 liquidationMr) = MARGIN_RATIOS.takerMarginRatios();
//         _storeTaker(
//             posId,
//             (acc.equity - acc.pnl + acc.netUsdDelta).toUint256().toUint128(),
//             acc.netPerpDelta,
//             0,
//             liquidationMr
//         );
//         _moveOpenInterest(0, acc.netPerpDelta);
//     }

//     function _closeMaker(uint256 posId, address holder, MakerAccounting memory acc) internal {
//         SafeTransferLib.safeTransfer(USDC, holder, uint256(acc.equity - acc.pnl + acc.netUsdDelta));
//         _burn(posId);
//         delete positions[posId];
//     }

//     function _finalizeMakerWithoutLiquidity(uint256 posId, address holder, MakerDetails memory maker, MakerAccounting memory acc) internal {
//         _clearTickIfUnused(maker.tickLower);
//         _clearTickIfUnused(maker.tickUpper);

//         if (acc.netPerpDelta != 0) {
//             _convertMakerToTaker(posId, acc);
//         } else {
//             _closeMaker(posId, holder, acc);
//         }

//         delete makerDetails[posId];
//     }

//     function _closeTaker(uint256 posId, address holder, uint256 payout) internal {
//         SafeTransferLib.safeTransfer(USDC, holder, payout);
//         _burn(posId);
//         delete positions[posId];
//         delete takerDetails[posId];
//     }
// }
