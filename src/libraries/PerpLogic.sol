// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpVault} from "../PerpVault.sol";
import {IPerpManager as Mgr} from "../interfaces/IPerpManager.sol";
import "./Constants.sol";
import {Ema} from "./Ema.sol";
import {Funding} from "./Funding.sol";
import {Quoter} from "./Quoter.sol";
import {SignedMath} from "./SignedMath.sol";
import {UniV4Router as Router} from "./UniV4Router.sol";
import {UtilizationFee} from "./UtilizationFee.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title PerpLogic
/// @notice Library for the logic of the perp manager
library PerpLogic {
    using Ema for Ema.State;
    using FixedPointMathLib for *;
    using StateLibrary for IPoolManager;
    using SafeCastLib for *;
    using SignedMath for int256;
    using SafeTransferLib for address;
    using Funding for *;
    using UtilizationFee for *;

    /* FUNCTIONS */

    /// @notice Creates a new perp and stores it in the passed mapping
    /// @param perpConfigs The mapping containing all immutable perp configs
    /// @param perpStates The mapping containing all perp states
    /// @param params The parameters for creating the perp
    /// @return perpId The ID of the newly created perp
    function createPerp(
        mapping(PoolId => Mgr.PerpConfig) storage perpConfigs,
        mapping(PoolId => Mgr.PerpState) storage perpStates,
        Mgr.CreatePerpParams calldata params
    ) external returns (PoolId perpId) {
        uint256 beaconIndexX96 = IBeacon(params.beacon).index();
        uint160 startingSqrtPriceX96 = beaconIndexX96.mulSqrt(UINT_Q96).toUint160();
        if (startingSqrtPriceX96 < MIN_SQRT_PRICE_X96) revert Mgr.StartingSqrtPriceTooLow();
        if (startingSqrtPriceX96 > MAX_SQRT_PRICE_X96) revert Mgr.StartingSqrtPriceTooHigh();

        // prepare params for creating a pool in Uniswap
        Router.CreatePoolConfig memory config = Router.CreatePoolConfig(TICK_SPACING, startingSqrtPriceX96);

        // execute the create pool action using an encoded config, obtaining an encoded key for the newly created pool
        bytes memory encodedPoolKey = Router.executeAction(Router.CREATE_POOL, abi.encode(config));

        // decode the key and obtain the Uniswap poolId to use as the perpId
        PoolKey memory key = abi.decode(encodedPoolKey, (PoolKey));
        perpId = key.toId();

        perpConfigs[perpId] = Mgr.PerpConfig({
            key: key,
            creator: msg.sender,
            vault: address(new PerpVault(address(this))),
            beacon: params.beacon,
            emaTau: params.emaTau,
            fees: params.fees,
            marginRatios: params.marginRatios,
            lockupPeriod: params.lockupPeriod,
            sqrtPriceImpactLimit: params.sqrtPriceImpactLimit
        });

        // initialize the perp's EMA states for mark and index prices
        perpStates[perpId].markEma.initialize(startingSqrtPriceX96, uint32(block.timestamp));
        perpStates[perpId].indexEma.initialize(beaconIndexX96, uint32(block.timestamp));

        emit Mgr.PerpCreated(perpId, params.beacon, startingSqrtPriceX96, beaconIndexX96);
    }

    /// @notice Opens a new maker or taker position in a perp
    /// @dev The struct encoded into `encodedParams` should correspond to the type of position being opened (`isMaker`)
    /// @param perpConfig The config defining the perp to open the position in
    /// @param perpState The state of the perp to open the position in
    /// @param encodedParams The encoded parameters for opening the position (an encoded maker or taker params struct)
    /// @param isMaker Whether the position is a maker position. If false, the position is a taker position
    /// @param revertChanges Whether to revert the changes (and thus not change state)
    /// @return pos The details of the opened position
    function openPos(
        Mgr.PerpConfig calldata perpConfig,
        Mgr.PerpState storage perpState,
        uint24 protocolFee,
        uint256 posId,
        bytes calldata encodedParams,
        bool isMaker,
        bool revertChanges
    ) external returns (Mgr.Position memory pos) {
        PoolId perpId = perpConfig.key.toId();
        pos.perpId = perpId;

        (uint160 sqrtPriceX96, int24 startTick,,) = POOL_MANAGER.getSlot0(perpId);

        // update cumulative funding trackers based on funding per second at last update and seconds passed since then
        perpState.funding.updateCumlFunding(sqrtPriceX96);
        // update cumulative utilizations based on util fee per second at last update and seconds passed since then
        perpState.utilization.updateCumlUtilization(perpConfig.key, perpState.longOI + perpState.shortOI);

        // set known position details; cumlFunding, badDebt, & cumlUtil wont change for the remainder of this function
        pos.entryCumlFundingX96 = perpState.funding.cumlFundingX96;
        pos.entryCumlBadDebtX96 = perpState.cumlBadDebtX96;
        pos.entryCumlUtilizationX96 = perpState.utilization.cumlUtilizationX96;

        uint256 notional;
        int24 tickLower;
        int24 tickUpper;

        // we need to know how to decode `encodedParams`, which is based on if a maker or taker position is being opened
        if (isMaker) {
            Mgr.OpenMakerPositionParams memory params = abi.decode(encodedParams, (Mgr.OpenMakerPositionParams));

            if (params.liquidity == 0) revert Mgr.ZeroLiquidity();
            if (params.tickLower < MIN_TICK || params.tickUpper > MAX_TICK) revert Mgr.TicksOutOfBounds();

            pos.margin = params.margin;

            tickLower = params.tickLower;
            tickUpper = params.tickUpper;

            // check if ticks defining the maker's range are initialized in Uniswap before the liquidity is added
            // if not, initialize them in our funding state using startTick as the current tick
            if (!Router.isTickInitialized(perpId, tickLower)) perpState.funding.initTick(tickLower, startTick);
            if (!Router.isTickInitialized(perpId, tickUpper)) perpState.funding.initTick(tickUpper, startTick);

            // obtain cumulative funding values in certain ranges at entry time, used to calculate funding owed at close
            (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96) =
                perpState.funding.cumlFundingRanges(tickLower, tickUpper, startTick);

            // use provided and calculated values to assign maker-specific details
            pos.makerDetails = Mgr.MakerDetails({
                unlockTimestamp: uint32(block.timestamp) + perpConfig.lockupPeriod.lockupPeriod(perpConfig),
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: params.liquidity,
                entryCumlFundingBelowX96: cumlFundingBelowX96,
                entryCumlFundingWithinX96: cumlFundingWithinX96,
                entryCumlFundingDivSqrtPWithinX96: cumlFundingDivSqrtPWithinX96
            });

            // prepare a config specifying adding liquidity to perp's Uniswap pool in the defined tick range
            Router.LiquidityConfig memory config = Router.LiquidityConfig({
                poolKey: perpConfig.key,
                positionId: posId, // positionId is used as salt (also specified at close to identify position)
                isAdd: true,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityToMove: params.liquidity,
                amount0Limit: params.maxAmt0In,
                amount1Limit: params.maxAmt1In
            });

            // execute the modify liquidity action using an encoded config & obtain encoded deltas of the tokens moved
            // decode deltas and assign them to the position. They will be negative (or zero) since tokens are sent in
            bytes memory encodedDeltas = Router.executeAction(Router.MODIFY_LIQUIDITY, abi.encode(config));
            (pos.entryPerpDelta, pos.entryUsdDelta) = abi.decode(encodedDeltas, (int256, int256));

            // it's okay if one delta is zero (e.g. a maker specifies a range above or below current tick) but not both
            if (pos.entryPerpDelta == 0 && pos.entryUsdDelta == 0) revert Mgr.ZeroDelta();

            uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);
            notional = pos.entryPerpDelta.abs().fullMulDiv(priceX96, UINT_Q96) + pos.entryUsdDelta.abs();

            if (!revertChanges) USDC.safeTransferFrom(msg.sender, perpConfig.vault, pos.margin);
        } else {
            Mgr.OpenTakerPositionParams memory params = abi.decode(encodedParams, (Mgr.OpenTakerPositionParams));
            if (params.margin < MIN_OPENING_MARGIN) revert Mgr.InvalidMargin();

            bool isLong = params.isLong;
            // notional value = margin * leverage
            notional = params.margin.fullMulDiv(SCALE_1E6, params.marginRatio);

            // calculate fees as percentages of notional value
            (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = perpConfig.fees.fees(perpConfig);
            uint256 creatorFeeAmt = notional.mulDiv(creatorFee, SCALE_1E6); // creatorFee * notional
            uint256 insuranceFeeAmt = notional.mulDiv(insuranceFee, SCALE_1E6); // insuranceFee * notional
            uint256 lpFeeAmt = notional.mulDiv(lpFee, SCALE_1E6); // lpFee * notional
            uint256 protocolFeeAmt = notional.mulDiv(protocolFee, SCALE_1E6); // protocolFee * notional

            pos.margin = params.margin;

            // update notional value to account for fees paid and keep the original margin ratio
            notional = pos.margin.fullMulDiv(SCALE_1E6, params.marginRatio);

            // before the swap moves the current tick, distribute 1/2 of the calculated LP & accumulated utilization
            // fees to LPs in range. Consideration: ranges passed during the middle of the swap are not donated to
            Router.executeAction(Router.DONATE, abi.encode(Router.DonateConfig(perpConfig.key, lpFeeAmt)));
            perpState.utilization.donateUtilizationFees(perpConfig.key, SCALE_1E6);

            // prepare a config specifying a swap of:
            // if long, exact amount of usd (currency1) in for at least unspecifiedAmountLimit perps (currency0) out
            // if short, at most unspecifiedAmountLimit perps (currency0) in for an exact amount of usd (currency1) out
            // for both cases, amountSpecified is the notional value of the position in usd (currency1) &
            // unspecifiedAmountLimit is the max perps sent in (for shorts) or min usd received out (for longs)
            Router.SwapConfig memory config = Router.SwapConfig({
                poolKey: perpConfig.key,
                isExactIn: isLong,
                zeroForOne: !isLong,
                amountSpecified: notional,
                // calculate the sqrt price at which the swap will stop and only be partially filled
                sqrtPriceLimitX96: sqrtPriceLimitX96(perpConfig, perpState, sqrtPriceX96, !isLong, false),
                unspecifiedAmountLimit: params.unspecifiedAmountLimit
            });

            // execute the swap action using an encoded config & obtain encoded deltas of the tokens moved. Then, decode
            // deltas and assign them to the position. If long, perpDelta > 0 & usdDelta < 0 since perps were sent in &
            // usd was received out. If short, perpDelta < 0 & usdDelta > 0 since perps were sent in & usd received out.
            bytes memory encodedDeltas = Router.executeAction(Router.SWAP, abi.encode(config));
            (pos.entryPerpDelta, pos.entryUsdDelta) = abi.decode(encodedDeltas, (int256, int256));

            // either delta being zero means tokens may have been received out for free (or sent in with no output)
            if (pos.entryPerpDelta == 0 || pos.entryUsdDelta == 0) revert Mgr.ZeroDelta();

            // revert if trade caused too much price impact or required more liquidity than available
            uint256 absUsdDelta = pos.entryUsdDelta.abs();
            if (notional != absUsdDelta && notional != absUsdDelta + 1) revert Mgr.CouldNotFullyFill();

            // insurance funds already in vault; just increment allowance for covering bad debt
            perpState.insurance += insuranceFeeAmt.toUint128();

            if (isLong) perpState.longOI += pos.entryPerpDelta.abs().toUint128();
            else perpState.shortOI += pos.entryPerpDelta.abs().toUint128();

            int24 endTick;
            (sqrtPriceX96, endTick,,) = POOL_MANAGER.getSlot0(perpId);

            // after price has moved, replicate crossing the ticks that were crossed in Uniswap in our tick mapping
            // if long, we move upward from startTick to endTick. If short, we move downward from startTick to endTick
            perpState.funding.crossTicks(POOL_MANAGER, perpId, startTick, endTick, perpConfig.key.tickSpacing, !isLong);

            // use params.margin instead of pos.margin since this includes the fees paid
            if (!revertChanges) {
                USDC.safeTransferFrom(msg.sender, perpConfig.vault, params.margin + insuranceFeeAmt + lpFeeAmt);
                USDC.safeTransferFrom(msg.sender, perpConfig.creator, creatorFeeAmt);
                USDC.safeTransferFrom(msg.sender, address(this), protocolFeeAmt);
            }
        }

        // disallow low margin amts that may cause potential rounding issues, else store pos in perp positions mapping
        if (pos.margin < MIN_OPENING_MARGIN) revert Mgr.InvalidMargin();

        // margin ratio = margin / notional value
        if (notional == 0) revert Mgr.ZeroNotional();
        uint256 mr = pos.margin.fullMulDiv(SCALE_1E6, notional);
        pos.marginRatios = perpConfig.marginRatios.marginRatios(perpConfig, isMaker);

        // ensure margin ratio is within bounds
        if (mr < pos.marginRatios.min || mr > pos.marginRatios.max) revert Mgr.InvalidMarginRatio();

        // update EMA states (time has passed since last update & sqrtPriceX96 has changed if taker pos opened)
        perpState.markEma.update(sqrtPriceX96, uint32(block.timestamp), perpConfig.emaTau);
        perpState.indexEma.update(IBeacon(perpConfig.beacon).index(), uint32(block.timestamp), perpConfig.emaTau);

        // fundingPerSec updated after price change & new EMA update to capture latest mark & index EMAs
        perpState.updateFundingPerSecond(perpConfig.beacon, sqrtPriceX96, perpConfig.emaTau);
        // update util fee per second to capture new utilization ratio
        perpState.utilization.updateUtilFeePerSec(perpConfig.fees.utilizationFee(perpConfig.key));

        // if quoting, we revert with final deltas. This should be caught by a try-catch and the reason can be parsed
        if (revertChanges) revert Quoter.OpenQuote(pos.entryPerpDelta, pos.entryUsdDelta);

        emit Mgr.PositionOpened(
            perpId,
            sqrtPriceX96,
            perpState.longOI,
            perpState.shortOI,
            posId,
            isMaker,
            pos.entryPerpDelta,
            pos.entryUsdDelta,
            tickLower,
            tickUpper
        );
    }

    /// @notice Adjusts the notional size of an open taker position
    /// @param perpConfig The config defining the perp to adjust the notional size of a position in
    /// @param perpState The state of the perp to adjust the notional size of a position in
    /// @param pos The position to adjust the notional size of
    /// @param params The parameters for adjusting the notional size
    /// @param protocolFee The protocol fee percentage
    function adjustNotional(
        Mgr.PerpConfig calldata perpConfig,
        Mgr.PerpState storage perpState,
        Mgr.Position storage pos,
        Mgr.AdjustNotionalParams calldata params,
        uint24 protocolFee
    ) external {
        if (pos.makerDetails.liquidity != 0) revert Mgr.MakerNotAllowed();
        if (params.usdDelta == 0) revert Mgr.ZeroDelta();

        (uint160 sqrtPriceX96, int24 startTick,,) = POOL_MANAGER.getSlot0(pos.perpId);
        perpState.funding.updateCumlFunding(sqrtPriceX96);
        perpState.utilization.updateCumlUtilization(perpConfig.key, perpState.longOI + perpState.shortOI);

        int256 funding = perpState.funding.payment(pos, startTick);
        uint256 utilizationFeeAmt = perpState.utilization.calcUtilFeeAmt(pos);
        uint256 adl = (perpState.cumlBadDebtX96 - pos.entryCumlBadDebtX96).mulDiv(pos.entryPerpDelta.abs(), UINT_Q96);

        if (pos.entryPerpDelta > 0) perpState.longOI -= pos.entryPerpDelta.abs().toUint128();
        else perpState.shortOI -= pos.entryPerpDelta.abs().toUint128();

        bool isBuy = params.usdDelta < 0;
        Router.SwapConfig memory config = Router.SwapConfig({
            poolKey: perpConfig.key,
            isExactIn: isBuy,
            zeroForOne: !isBuy,
            amountSpecified: params.usdDelta.abs(),
            sqrtPriceLimitX96: sqrtPriceLimitX96(perpConfig, perpState, sqrtPriceX96, !isBuy, false),
            unspecifiedAmountLimit: params.perpLimit
        });

        bytes memory encodedDeltas = Router.executeAction(Router.SWAP, abi.encode(config));
        (int256 swapPerpDelta, int256 swapUsdDelta) = abi.decode(encodedDeltas, (int256, int256));

        if (swapPerpDelta == 0 || swapUsdDelta == 0) revert Mgr.ZeroDelta();
        if (params.usdDelta.abs() != swapUsdDelta.abs()) revert Mgr.CouldNotFullyFill();

        pos.entryUsdDelta += swapUsdDelta;
        pos.entryPerpDelta += swapPerpDelta;

        if (pos.entryPerpDelta > 0) perpState.longOI += pos.entryPerpDelta.abs().toUint128();
        else perpState.shortOI += pos.entryPerpDelta.abs().toUint128();

        int24 endTick;
        (sqrtPriceX96, endTick,,) = POOL_MANAGER.getSlot0(pos.perpId);
        perpState.funding.crossTicks(POOL_MANAGER, pos.perpId, startTick, endTick, perpConfig.key.tickSpacing, !isBuy);

        // calculate trading fees on the swap notional (same as openPos)
        uint256 swapNotional = swapUsdDelta.abs();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = perpConfig.fees.fees(perpConfig);
        uint256 creatorFeeAmt = swapNotional.mulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = swapNotional.mulDiv(insuranceFee, SCALE_1E6);
        uint256 lpFeeAmt = swapNotional.mulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = swapNotional.mulDiv(protocolFee, SCALE_1E6);

        // subtract all fees from margin (accrued fees + trading fees)
        uint256 totalTradingFees = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt;
        pos.margin = (int256(pos.margin) - funding - int256(utilizationFeeAmt) - int256(adl) - int256(totalTradingFees))
        .toUint256();

        // distribute trading fees (same pattern as openPos)
        Router.executeAction(Router.DONATE, abi.encode(Router.DonateConfig(perpConfig.key, lpFeeAmt)));
        perpState.utilization.donateUtilizationFees(perpConfig.key, SCALE_1E6);
        perpState.insurance += insuranceFeeAmt.toUint128();
        USDC.safeTransferFrom(perpConfig.vault, perpConfig.creator, creatorFeeAmt);
        USDC.safeTransferFrom(perpConfig.vault, address(this), protocolFeeAmt);

        // 10. store new entry position details
        pos.entryCumlFundingX96 = perpState.funding.cumlFundingX96;
        pos.entryCumlBadDebtX96 = perpState.cumlBadDebtX96;
        pos.entryCumlUtilizationX96 = perpState.utilization.cumlUtilizationX96;

        // 11. update perp state (funding rate, utilization rate, etc.)
        (sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(perpConfig.key.toId());
        perpState.markEma.update(sqrtPriceX96, uint32(block.timestamp), perpConfig.emaTau);
        perpState.indexEma.update(IBeacon(perpConfig.beacon).index(), uint32(block.timestamp), perpConfig.emaTau);
        perpState.updateFundingPerSecond(perpConfig.beacon, sqrtPriceX96, perpConfig.emaTau);
        perpState.utilization.updateUtilFeePerSec(perpConfig.fees.utilizationFee(perpConfig.key));

        // 12. simulate closing to get notional value - done in PerpManager
        // 13. calculate and check margin ratio - done in PerpManager

        emit Mgr.NotionalAdjusted(
            pos.perpId,
            sqrtPriceX96,
            perpState.longOI,
            perpState.shortOI,
            params.posId,
            pos.entryPerpDelta,
            swapPerpDelta,
            swapUsdDelta,
            funding,
            utilizationFeeAmt,
            adl,
            totalTradingFees
        );
    }

    /// @notice Adds or subtracts margin from an open position
    /// @param perpConfig The config defining the perp to adjust the margin of a postion in
    /// @param perpState The state of the perp to adjust the margin of a position in
    /// @param params The parameters for adjusting the margin
    function adjustMargin(
        Mgr.PerpConfig calldata perpConfig,
        Mgr.PerpState storage perpState,
        Mgr.Position storage pos,
        address holder,
        Mgr.AdjustMarginParams calldata params,
        int256 netMargin,
        uint256 notional
    ) external {
        if (params.marginDelta == 0) revert Mgr.InvalidMarginDelta();

        // if taker, notional value = (perp amount * price)
        (uint160 sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(perpConfig.key.toId());

        // mark unchanged, but time passed — update cumuls, update EMAs, & refresh funding rate w/ latest EMAs
        perpState.funding.updateCumlFunding(sqrtPriceX96);
        // update cumulative utilizations based on util fee per second at last update and seconds passed since then
        perpState.utilization.updateCumlUtilization(perpConfig.key, perpState.longOI + perpState.shortOI);

        perpState.markEma.update(sqrtPriceX96, uint32(block.timestamp), perpConfig.emaTau);
        perpState.indexEma.update(IBeacon(perpConfig.beacon).index(), uint32(block.timestamp), perpConfig.emaTau);

        perpState.updateFundingPerSecond(perpConfig.beacon, sqrtPriceX96, perpConfig.emaTau);
        perpState.utilization.updateUtilFeePerSec(perpConfig.fees.utilizationFee(perpConfig.key));

        // margin ratio = margin / notional value
        uint256 adjustedNetMargin = uint256(FixedPointMathLib.max(netMargin + params.marginDelta, 0));
        uint256 mr = adjustedNetMargin.fullMulDiv(SCALE_1E6, notional);
        if (mr < pos.marginRatios.min || mr > pos.marginRatios.max) revert Mgr.InvalidMarginRatio();

        pos.margin = (pos.margin.toInt256() + params.marginDelta).toUint256();
        if (pos.margin < MIN_OPENING_MARGIN) revert Mgr.InvalidMargin();

        // if margin delta is positive, pull margin added from sender; else send margin removed to holder
        if (params.marginDelta > 0) USDC.safeTransferFrom(msg.sender, perpConfig.vault, params.marginDelta.abs());
        else USDC.safeTransferFrom(perpConfig.vault, holder, params.marginDelta.abs());

        emit Mgr.MarginAdjusted(pos.perpId, params.posId, pos.margin);
    }

    /// @notice Closes an open maker or taker position
    /// @param perpConfig The config defining the perp to close the position in
    /// @param perpState The state of the perp to close the position in
    /// @param params The parameters for closing the position
    /// @param revertChanges Whether to revert the changes (and thus not change state)
    function closePosition(
        Mgr.PerpConfig calldata perpConfig,
        Mgr.PerpState storage perpState,
        Mgr.Position storage pos,
        address holder,
        Mgr.ClosePositionParams calldata params,
        bool revertChanges
    ) external returns (bool isLiquidation, bool isPartialClose) {
        PoolId perpId = perpConfig.key.toId();

        (uint160 sqrtPriceX96, int24 startTick,,) = POOL_MANAGER.getSlot0(perpId);

        // update cumulative funding trackers based on funding per second at last update and seconds passed since then
        perpState.funding.updateCumlFunding(sqrtPriceX96);
        // update cumulative utilizations based on util fee per second at last update and seconds passed since then
        perpState.utilization.updateCumlUtilization(perpConfig.key, perpState.longOI + perpState.shortOI);

        bytes memory encodedDeltas; // this will be filled in with either a modify liquidity action or swap action
        bool isMaker = pos.makerDetails.liquidity > 0; // takers don't use Position.MakerDetails, so == 0 if taker

        bool isLocked;
        if (isMaker) {
            Mgr.MakerDetails memory makerPos = pos.makerDetails;
            // if reverting changes for a quote, we ignore the lock up period check
            isLocked = !revertChanges && block.timestamp < makerPos.unlockTimestamp;

            // prepare config for removing exact amount of liquidity provided at entry with same position specifics
            Router.LiquidityConfig memory config = Router.LiquidityConfig({
                poolKey: perpConfig.key,
                positionId: params.posId, // salt is same posId used on entry
                isAdd: false,
                tickLower: makerPos.tickLower,
                tickUpper: makerPos.tickUpper,
                liquidityToMove: makerPos.liquidity,
                amount0Limit: params.minAmt0Out,
                amount1Limit: params.minAmt1Out
            });

            // execute using encoded config & fill in encodedDeltas with token movements
            encodedDeltas = Router.executeAction(Router.MODIFY_LIQUIDITY, abi.encode(config));

            // clear ticks that were also cleared in corresponding Uniswap pool (they would no longer be initialized)
            if (!Router.isTickInitialized(perpId, makerPos.tickLower)) perpState.funding.clear(makerPos.tickLower);
            if (!Router.isTickInitialized(perpId, makerPos.tickUpper)) perpState.funding.clear(makerPos.tickUpper);
        } else {
            // if entryPerpDelta > 0, perps were taken from the pool on entry & held on (long)
            // if entryPerpDelta < 0, perps were borrowed and sent into the pool on entry & a debt was held (short)
            bool isLong = pos.entryPerpDelta > 0;

            // prepare config for swapping the exact amount of perps held into the pool for usd out (longs) or for
            // swapping in however much usd is needed to get out the amount of perps making up debt owed (shorts)
            Router.SwapConfig memory config = Router.SwapConfig({
                poolKey: perpConfig.key,
                isExactIn: isLong, // currency0 (perps) is always the specified one here
                zeroForOne: isLong, // 0 (perps) in for 1 (usd) out (longs) / 1 (perps) in for 0 (usd) out (shorts)
                amountSpecified: pos.entryPerpDelta.abs(),
                sqrtPriceLimitX96: sqrtPriceLimitX96(perpConfig, perpState, sqrtPriceX96, isLong, revertChanges),
                unspecifiedAmountLimit: isLong ? params.minAmt1Out : params.maxAmt1In
            });

            // execute using encoded config & fill in encodedDeltas with token movements
            encodedDeltas = Router.executeAction(Router.SWAP, abi.encode(config));

            if (isLong) perpState.longOI -= pos.entryPerpDelta.abs().toUint128();
            else perpState.shortOI -= pos.entryPerpDelta.abs().toUint128();

            // cross the same ticks the corresponding Uniswap pool did during the swap
            int24 endTick;
            (sqrtPriceX96, endTick,,) = POOL_MANAGER.getSlot0(perpId);
            perpState.funding.crossTicks(POOL_MANAGER, perpId, startTick, endTick, perpConfig.key.tickSpacing, isLong);
        }

        // makers: both deltas >= 0 since tokens were taken out. taker longs: perpDelta < 0 & usdDelta > 0 since perps
        // sent in & usd received out. taker shorts: perpDelta > 0 & usdDelta < 0 since perps taken out & usd sent in
        (int256 exitPerpDelta, int256 exitUsdDelta) = abi.decode(encodedDeltas, (int256, int256));

        // for takers, notional = value of perps sent in / out (equivalent to value of usd exchanged)
        uint256 notional = exitUsdDelta.abs();
        // makers don't exchange one token for another, so exitUsdDelta just represents the value of usd received. The
        // value of perps received needs to be seperately accounted for (perp amount * price)
        uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);
        if (isMaker) notional += exitPerpDelta.abs().fullMulDiv(priceX96, UINT_Q96);

        // netDelta = amount left over after liquidity modifications / swaps for user (if < 0, this amount is owed)
        int256 netUsdDelta = pos.entryUsdDelta + exitUsdDelta;
        int256 netPerpDelta = pos.entryPerpDelta + exitPerpDelta;

        // the amount paid due to funding accrued since entry; if > 0, holder pays amt; if < 0, amt paid to holder
        int256 funding = perpState.funding.payment(pos, startTick);

        // calculate utilization fee based on position
        uint256 utilizationFeeAmt = perpState.utilization.calcUtilFeeAmt(pos);

        // (perp.cumlBadDebtX96 - pos.entryCumlBadDebtX96) = amount of bad debt per position size created since entry
        // adl payment = (bad debt per position size * position size); lowest possible payment is 0
        // only takers are charged ADL since only takers contribute to OI (the denominator in cumlBadDebtX96 calculation)
        uint256 adl = isMaker
            ? 0
            : (perpState.cumlBadDebtX96 - pos.entryCumlBadDebtX96).mulDiv(pos.entryPerpDelta.abs(), UINT_Q96);

        // settle outstanding usd balance from pool actions, funding accrued since entry and adl payment for bad debt
        int256 netMargin = int256(pos.margin) + netUsdDelta - funding - int256(utilizationFeeAmt) - int256(adl);

        // we calculate what the liquidation fee would be if this position were to be liquidated since it contributes to
        // the margin ratio calculation (liquidation fee amt = notional * liquidation fee percentage)
        uint256 liquidationFeeAmt = notional.mulDiv(perpConfig.fees.liquidationFee(perpConfig), SCALE_1E6);

        int256 unadjustedNetMargin;
        if (netMargin <= 0) {
            // if position didn't have enough margin to cover all costs this is an insolvent liquidation, and bad debt
            // is created. someone else is expecting to be paid what this position owes, but this pos can't pay for it
            uint256 badDebt = netMargin.abs();

            if (perpState.insurance >= badDebt) {
                // if there is enough insurance to cover the bad debt, use it and decrement available insurance
                perpState.insurance -= badDebt.toUint128();
            } else {
                // otherwise, use as much insurance as available
                badDebt -= perpState.insurance;
                perpState.insurance = 0;

                // TODO: risk that total taker margin < bad debt, then use makers
                // remaining bad debt is paid for by all other open taker positions. this is represented by incrementing
                // cumlBadDebt by the bad debt created per open position size. When takers close, they have to pay the
                // amount this tracker grew since entry per position size owned
                uint256 oi = perpState.longOI + perpState.shortOI;
                if (oi > 0) perpState.cumlBadDebtX96 += badDebt.mulDivUp(UINT_Q96, oi);
            }

            // TODO: incentivize ADL liquidations
            // this was a liquidation; there is nothing left to provide liquidator as reward; holder gets nothing back
            unadjustedNetMargin = netMargin;
            (isLiquidation, liquidationFeeAmt, netMargin) = (true, 0, 0);
        } else if (uint256(netMargin) <= liquidationFeeAmt) {
            // if the position has enough margin to cover all costs but the liquidation fee, it is a solvent liquidation
            // the liquidator gets whatever margin is left as reward; the holder gets nothing back
            unadjustedNetMargin = netMargin;
            (isLiquidation, liquidationFeeAmt, netMargin) = (true, uint256(netMargin), 0);
        } else {
            // if the position has enough margin to cover all costs and the liquidation fee, we check if the margin
            // ratio of the position (including the liquidation fee) is below the liquidation margin ratio
            uint256 marginRatioAfterLiqFee = (uint256(netMargin) - liquidationFeeAmt).mulDiv(SCALE_1E6, notional);

            // if it is, it's a solvent liquidation; liquidator gets full fee as reward; holder gets the remainder back
            // otherwise, this isn't a liquidation, just a normal close - there is no liquidation fee
            isLiquidation = marginRatioAfterLiqFee <= pos.marginRatios.liq;
            if (!isLiquidation) liquidationFeeAmt = 0;
            else netMargin -= int256(liquidationFeeAmt);
            unadjustedNetMargin = netMargin;
        }

        // donate utilization fees only if position is solvent (not creating bad debt)
        // this prevents LPs from receiving fees that the position cannot actually pay
        if (!isMaker && netMargin > 0) perpState.utilization.donateUtilizationFees(perpConfig.key, SCALE_1E6);

        if (!isLiquidation && isLocked) revert Mgr.PositionLocked();

        if (!revertChanges) {
            // if this was a liquidation, transfer the liquidation fee to the liquidator
            if (isLiquidation) USDC.safeTransferFrom(perpConfig.vault, msg.sender, liquidationFeeAmt);
        }

        // time passed and mark may have changed, so update EMAs and funding rate
        perpState.markEma.update(sqrtPriceX96, uint32(block.timestamp), perpConfig.emaTau);
        perpState.indexEma.update(IBeacon(perpConfig.beacon).index(), uint32(block.timestamp), perpConfig.emaTau);
        perpState.updateFundingPerSecond(perpConfig.beacon, sqrtPriceX96, perpConfig.emaTau);
        // update util fee per second to capture new utilization ratio
        perpState.utilization.updateUtilFeePerSec(perpConfig.fees.utilizationFee(perpConfig.key));

        // capture maker details before they may be deleted (for event emission)
        int24 eventTickLower = pos.makerDetails.tickLower;
        int24 eventTickUpper = pos.makerDetails.tickUpper;

        // if there is left over perp directional exposure (a maker closed at a different price than they opened at or a
        // partial close occured due to sqrtPriceLimit being hit), we create a new taker position to cover it
        if (netPerpDelta != 0) {
            isPartialClose = true;

            // residual position must have sufficient margin to be a valid position
            if (uint256(netMargin) < MIN_OPENING_MARGIN) revert Mgr.InvalidMargin();

            // new taker position uses leftover margin from closed position
            pos.margin = uint256(netMargin);
            // netPerpDelta is the remaining perp exposure:
            // if > 0, this is long exposure and they hold perps to swap into the pool for usd out
            // if < 0, this is short exposure and a perp debt; holder must swap in usd to get out perps to repay it
            pos.entryPerpDelta = netPerpDelta;
            // netPerpDelta was accounted into netMargin, so there is no left over usd balance to settle
            pos.entryUsdDelta = 0;
            // taker position is subject to funding, ADL (accounted through cumlBadDebtX96), and utilization fees
            pos.entryCumlFundingX96 = perpState.funding.cumlFundingX96;
            pos.entryCumlBadDebtX96 = perpState.cumlBadDebtX96;
            pos.entryCumlUtilizationX96 = perpState.utilization.cumlUtilizationX96;

            delete pos.makerDetails;

            // update margin ratios to taker ratios (position is now a taker regardless of what it was before)
            pos.marginRatios = perpConfig.marginRatios.marginRatios(perpConfig, false);

            // validate margin ratio is within taker bounds
            // residual notional = abs(netPerpDelta) * price
            uint256 residualNotional = netPerpDelta.abs().fullMulDiv(priceX96, UINT_Q96);
            if (residualNotional > 0) {
                uint256 mr = pos.margin.fullMulDiv(SCALE_1E6, residualNotional);
                if (mr < pos.marginRatios.min) revert Mgr.InvalidMarginRatio();
            }

            if (netPerpDelta > 0) perpState.longOI += netPerpDelta.abs().toUint128();
            else perpState.shortOI += netPerpDelta.abs().toUint128();
        } else {
            // if no left over perp exposure, holder gets the remaining margin back (no new position needed)
            if (!revertChanges) USDC.safeTransferFrom(perpConfig.vault, holder, uint256(netMargin));
        }

        // emit event after isPartialClose is determined
        emit Mgr.PositionClosed(
            perpId,
            sqrtPriceX96,
            perpState.longOI,
            perpState.shortOI,
            params.posId,
            isMaker,
            isLiquidation,
            isPartialClose,
            exitPerpDelta,
            exitUsdDelta,
            eventTickLower,
            eventTickUpper,
            netUsdDelta,
            funding,
            utilizationFeeAmt,
            adl,
            liquidationFeeAmt,
            netMargin
        );

        // if quote, revert with closed pos details
        if (revertChanges) {
            revert Quoter.CloseQuote(netUsdDelta, funding, unadjustedNetMargin, isLiquidation, notional);
        }
    }

    /// @notice Calculates the sqrt price limit for a swap using maximum allowed deviation from mark EMA
    /// @dev Used in openPosition and closePosition swaps
    /// @param perpState The state of the perp to calculate the sqrt price limit for
    /// @param sqrtPriceX96 The current sqrt price of the perp
    /// @param zeroForOne Whether currency0 is being swapped in for currency1 (if false, currency1 in for currency0 out)
    /// @param isQuoting Whether this is a quote (and thus we should use the max price limit)
    /// @return limit The sqrt price limit for the swap
    function sqrtPriceLimitX96(
        Mgr.PerpConfig calldata perpConfig,
        Mgr.PerpState storage perpState,
        uint160 sqrtPriceX96,
        bool zeroForOne,
        bool isQuoting
    ) internal returns (uint160 limit) {
        // get the EMA sqrt price of the perp
        uint256 emaSqrtPX96 = perpState.markEma.current(sqrtPriceX96, uint32(block.timestamp), perpConfig.emaTau);
        // the sqrt factor used on emaSqrtPX96 to get a sqrt price limit is based on swap direction
        // e.g. on a long, 10% higher than current emaPrice would have a multiplier of sqrt(1.1) * 2^96
        uint256 multiplierX96 = perpConfig.sqrtPriceImpactLimit.sqrtPriceImpactLimit(perpConfig, zeroForOne);

        // sqrtPriceLimit = emaSqrtPrice * multiplier; e.g. when price is 100$ and there is a 10% allowed upward
        // movement, sqrtPriceLimit = sqrt(1.1) * sqrt(100) = sqrt(110)
        uint256 limit256 = emaSqrtPX96.fullMulDiv(multiplierX96, UINT_Q96);

        // if the computed sqrt price limit lies outside the min or max bounds of a Uniswap pool, restrict it
        // if this is used for a quote, we override the limit to allow a full swap
        if (limit256 > MAX_SQRT_PRICE_X96 || (isQuoting && !zeroForOne)) limit256 = MAX_SQRT_PRICE_X96 - 1;
        if (limit256 < MIN_SQRT_PRICE_X96 || (isQuoting && zeroForOne)) limit256 = MIN_SQRT_PRICE_X96 + 1;
        return limit256.toUint160();
    }
}
