// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Constants.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {LibString} from "@solady/src/utils/LibString.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SignedFixedPointMathLib} from "./libraries/SignedFixedPointMathLib.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta as Delta, toBalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev GENERAL DEFINITIONS
/// * ammPrice: Price implied by the market's Uniswap V4 pool.
/// * indexValue: External reference value provided by the market's beacon.
/// * markPrice: Estimated fair perp price produced by the market's Pricing module.
/// * margin: Settled USD collateral backing a position. PnL, funding, fees, and other cash flows are paid from and
///   credited to this balance.
///
/// * perpDelta: Net perp balance of a position. If negative, the position owes this amount of perps to the market.
/// * usdDelta: Net USD balance of a position. If negative, the position owes this amount of USD to the market.
///
/// * positionValue: The estimated fair value of a position.
///   - Takers: |perpDelta| * markPrice
///   - Makers: |perpDelta| * markPrice + |usdDelta|
///
/// * liquidityValue: The estimated fair value of a liquidity position's AMM inventory (makers only)
///   - Makers: positionValue(getAmountsForLiquidity())
///
/// * unrealizedPnl:
///   - Takers: perpDelta * markPrice + usdDelta
///   - Makers: liquidityValue - positionValue
///
/// * realizedPnl: entryUsdDelta + exitUsdDelta
///   - Note: When taker positions are settled, netPerpDelta == 0. For makers, this may not be true. In this case,
///     residual netPerpDelta is converted into a taker position, which may realize additional pnl on settlement.
///
/// * equity: margin + unrealizedPnl + realizedPnl - funding - fees
///
/// * marginRatio: equity / positionValue

/// @dev UNISWAP & AMM MECHANICS
/// This perp references a Uniswap V4 pool to handle pricing and liquidity mechanics.
///
/// When a market is created, two ERC20 accounting tokens are deployed and used to initialize a new Uniswap V4 pool:
///   - currency0: represents perp contracts
///   - currency1: represents USD
///
/// These tokens are purely internal accounting units and have no intrinsic value. They exist only to represent balances
/// used for AMM pricing calculations.
///
/// All ERC20 accounting tokens are held inside the Uniswap V4 PoolManager. This perp is then minted ERC6909 tokens
/// which are transferred between this contract and the PoolManager to track internal positions.
///
/// Users never interact with the Uniswap pool directly. Instead, all actions are routed through this contract. When a
/// user performs an action:
///
/// 1. The perp computes appropriate token deltas.
/// 2. This contract transfers accounting tokens to or from the PoolManager.
/// 3. Resulting balances are used to update the position's credits and debts.
///
/// Users never receive accounting tokens directly. These token movements exist only to maintain the correct internal
/// accounting for AMM state and user positions.

/// @dev MAKER POSITIONS
/// Makers borrow assets from the market and supply them as passive liquidity within a specified price range in exchange
/// for a share of trading fees generated from in-range taker volume.
///
/// When opening a maker position, the maker borrows some combination of perps and USD from the market depending on the
/// chosen price range and its relative position to the current price:
///
///   - If the range is entirely above the price, the position consists only of perps. These perps act as inventory for
///     buyers: takers buy perps from the maker and pay USD, pushing the price upward through the range.
///
///   - If the range is entirely below the price, the position consists only of USD. This USD acts as inventory for
///     sellers: takers sell perps to the maker and receive USD, pushing the price downward through the range.
///
///   - If the price lies within the range, the position holds both perps and USD. In this case the maker provides
///     inventory for both directions: takers buy perps as price moves up through the range and sell perps for USD as
///     price moves down through the range.
///
/// The borrowed assets are recorded as debt owed to the market. In return, the maker receives a liquidity amount L,
/// which represents a claim on the current inventory corresponding to that liquidity position.
///
/// As takers trade against the AMM, the inventory represented by L changes. The amounts of perps and USD the maker
/// would receive if they withdrew liquidity shift continuously as trades move the price through the range.
///
/// This occurs because the maker acts as the counterparty to taker trades. As the AMM price moves, the maker
/// temporarily holds exposure equivalent to an opposite-side taker position (i.e. an impermanent taker position).
///
/// To close a maker position, the liquidity delta must be reduced to zero. If the AMM price has moved since the
/// position was opened, the maker may still hold residual perp exposure from this impermanent taker position. This
/// residual exposure is converted into a permanent taker position, which must then be closed separately.

/// @dev TAKER POSITIONS
/// Takers buy or sell perps with leverage to take directional exposure. A taker position can be long or short.
///
/// Long positions have a positive perpDelta: the taker buys perps for USD and later sells them to close the position.
/// If the price rises, the taker sells the perps for more USD (profit). If the price falls, they receive less USD
/// (loss).
///
/// Short positions have a negative perpDelta: the taker borrows perps and sells them for USD. Later, they buy back
/// perps to repay the debt. If the price falls, the perps can be repurchased for less USD (profit). If the price rises,
/// they must pay more USD to close (loss).
///
/// Trades are facilitated through the AMM. The taker specifies a perp amount and whether to buy or sell it. The AMM
/// swaps this amount of perps for USD according to the current amm price and slippage.
///
/// After the swap, the position records two balances:
///   - perpDelta: the net perps held or owed by the position
///   - usdDelta: the net USD held or owed by the position
///
/// One of these balances represents inventory held by the position, while the other represents debt owed to the market.

/// @dev FUNDING
/// Funding is a time-based fee paid by one side of the market (longs or shorts) to the other. Funding accrues
/// continuously each second according to the current funding premium.
///
/// The funding premium is exposed by the market's Funding module. It represents the amount longs pay shorts per
/// |perpDelta| over a 24 hour period if the premium remained constant. If the premium is negative, shorts pay longs.
///
/// Funding incentivizes takers to trade such that the AMM price converges toward the index value.
///
/// The exact premium calculation depends on the specific Funding module implementation. In general, the larger the gap
/// between the AMM price and the index value, the larger the funding rate. The premium should be positive when the AMM
/// price is above the index value and negative when the AMM price is below it. An example calculation is:
///
///   premium = EMA(ammPrice - indexValue)
///
/// Makers also pay or receive funding when they hold an impermanent perp position. This exposure is treated the same as
/// a taker position for funding.
///
/// Funding accrues continuously but is only realized when a position is adjusted or closed. However, unrealized funding
/// still impacts equity and can cause a position to be liquidated.

/// @dev FEES
/// Takers pay volume-based fees on swaps. Volume is defined as the resulting |usdDelta| from a swap.
///
/// The following fees apply:
///
///   - creator fee: Reserved for the creator of the market through the designated feeRecipient address.
///
///   - insurance fee: Accrued to the insurance fund for bad debt coverage.
///
///   - LP fee: Distributed to maker positions whose liquidity range contains the final AMM price after the swap.
///
///   - protocol fee: Reserved for the protocol through the PerpFactory contract.
///
/// The creator, insurance, and LP fees are dynamic and exposed by the market's Fees module. The protocol fee is set
/// separately through the PerpFactory contract.
///
/// When a taker position is opened, initial fees are deducted from the position's margin. As a result, the opening
/// margin may be slightly lower than the specified margin. Whenever the position is adjusted or closed, additional fees
/// are settled against the position's margin.

/// @dev UTILIZATION
/// TODO

/// @dev MARGIN RATIOS & LIQUIDATIONS
/// When a maker or taker opens a position, its margin ratio must exceed the initial margin ratio specified by the
/// market's MarginRatios module. This module also provides the liquidation margin ratio, which is stored for the
/// position.
///
/// If a position's margin ratio falls below its liquidation margin ratio, it becomes eligible for liquidation.
/// Liquidation forcibly closes the position and charges a liquidation fee. The fee percentage is provided by the
/// market's Fees module.
///
/// The caller who performs the liquidation (the liquidator) receives this fee as an incentive to close unsafe positions
/// quickly.
///
/// Makers can also be liquidated. In this case, the maker position is first converted into a taker position. A new
/// liquidation margin ratio is then queried and stored for the resulting taker position. If the taker position's margin
/// ratio is already below this threshold, it may be liquidated immediately.

/// @dev BAD DEBT
/// Bad debt occurs when a position is closed with negative equity. In other words, the position's margin was
/// insufficient to cover its losses, leaving another participant expecting payment that the position cannot provide.
///
/// Ideally, positions are liquidated before their equity becomes negative. However, in extreme market conditions, bad
/// debt may still occur.
///
/// When bad debt is created, the insurance fund is used first to cover the loss. If the insurance balance is
/// sufficient, the debt is fully settled.
///
/// If the insurance fund is insufficient to cover the entire loss, the remainder is recorded as outstanding bad debt.
///
/// While outstanding bad debt exists, owner withdrawals and close payouts are charged a recapitalization fee. Insurance
/// inflows are also routed to repay bad debt before rebuilding the insurance fund.
///
/// TODO: Address cascade risk.

/// @dev PRICE IMPACT
/// Because pricing relies on an AMM, prices can be manipulated through large swaps, especially in low-liquidity
/// markets. To mitigate this, the PriceImpact module exposes a dynamic price impact cap.
///
/// This cap limits how far the mark price can move from its previous EMA within a single transaction. Any trade that
/// would push the mark beyond this bound will revert.

/// @dev MISC
/// TODO

contract Perp is IPerp, IUnlockCallback, ERC721, Ownable {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;

    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;

    uint256 public immutable EMA_WINDOW;

    PoolId public immutable POOL_ID;
    Currency public immutable CURRENCY_0;
    Currency public immutable CURRENCY_1;

    Modules public modules;

    uint256 public nextPosId = 1;
    mapping(uint256 => Position) public positions;
    mapping(uint256 => MakerDetails) public makerDetails;
    mapping(uint256 => TakerDetails) public takerDetails;

    FeeFund public feeFund;
    SolvencyState public solvencyState;
    OpenInterest public openInterest;
    Capacity public capacity;
    PricePair public emas;
    Cumulatives public cumulatives;
    Rates public rates;
    uint256 public protocolFee;

    mapping(int24 => TickInfo) public ticks;

    bytes32 public immutable NAME;
    bytes32 public immutable SYMBOL;
    bytes32 public immutable TOKEN_URI;

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* CONSTRUCTOR                                                */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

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
        protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();
        modules = _modules;
        EMA_WINDOW = emaWindow;
        _initializeOwner(owner);
        NAME = _name;
        SYMBOL = _symbol;
        TOKEN_URI = _tokenUri;

        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        POOL_ID = _poolKey.toId();

        emas = PricePair({ammPrice: index, index: index});
        rates.lastTouch = block.timestamp.toUint40();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* ERC721 METADATA                                            */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function name() public view override returns (string memory) {
        return LibString.fromSmallString(NAME);
    }

    function symbol() public view override returns (string memory) {
        return LibString.fromSmallString(SYMBOL);
    }

    function tokenURI(uint256) public view override returns (string memory) {
        return LibString.fromSmallString(TOKEN_URI);
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* VIEW                                                       */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, NULL_HOOKS);
    }

    function accrue() internal returns (Snapshot memory snap) {
        (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = state();
        snap.spots.index = modules.beacon.index().toUint128();

        Rates memory lastRates = rates;
        uint256 dt = block.timestamp - lastRates.lastTouch;
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        snap.emas = calcEmas(snap.spots, dt);
        snap.markPrice = markPrice(snap.spots, snap.emas);

        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        cumulatives.fundingX96 += fundingAccrued;
        cumulatives.fundingDivSqrtPX96 += fundingAccrued.sFullMulDiv(INT_Q96, snap.sqrtAmmPrice, false);

        uint256 dtDaysMultMark = dtDays.fullMulDiv(snap.markPrice, Q96);
        uint256 longUtilFeesAccrued = lastRates.longUtilFeePerDay * dtDaysMultMark;
        uint256 shortUtilFeesAccrued = lastRates.shortUtilFeePerDay * dtDaysMultMark;

        cumulatives.longUtilPaymentsX96 += longUtilFeesAccrued;
        cumulatives.shortUtilPaymentsX96 += shortUtilFeesAccrued;

        OpenInterest memory oi = openInterest;
        Capacity memory cap = capacity;
        if (cap.long != 0) cumulatives.longUtilEarningsX96 += longUtilFeesAccrued.fullMulDiv(oi.long, cap.long);
        if (cap.short != 0) cumulatives.shortUtilEarningsX96 += shortUtilFeesAccrued.fullMulDiv(oi.short, cap.short);
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* FEE RECIPIENT ACTIONS                                      */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function collectCreatorFees(address recipient) external onlyOwner {
        SafeTransferLib.safeTransfer(USDC, recipient, feeFund.creatorFees);
        feeFund.creatorFees = 0;
    }

    function collectProtocolFees(address recipient) external {
        require(PROTOCOL_FEE_MANAGER.canCollectProtocolFees(msg.sender), UnauthorizedCaller());
        SafeTransferLib.safeTransfer(USDC, recipient, feeFund.protocolFees);
        feeFund.protocolFees = 0;
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* UNRESTRICTED ACTIONS                                       */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function donate(uint128 amount) external {
        feeFund.insurance += creditInsurance(amount).toUint80();
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
    }

    function touch() external {
        Snapshot memory snap = accrue();
        refreshRatesAndEmas(snap.spots);
    }

    function syncProtocolFee() external {
        protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* MAKER ACTIONS                                              */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function openMaker(
        address holder,
        uint128 margin,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint256 maxAmt0In,
        uint256 maxAmt1In
    ) external returns (uint256 posId) {
        require(margin >= MIN_OPENING_MARGIN, MarginTooLow());
        require(liquidity != 0, ZeroLiquidity());
        require(tickLower >= MIN_TICK && tickUpper <= MAX_TICK, TicksOutOfBounds());

        posId = mintPosition(holder);

        Snapshot memory snap = accrue();
        refreshRatesAndEmas(snap.spots);

        if (!isTickInitialized(tickLower)) initTick(tickLower, snap.tick);
        if (!isTickInitialized(tickUpper)) initTick(tickUpper, snap.tick);

        (Delta delta,) = modifyLiq(posId, tickLower, tickUpper, liquidity.toInt128());
        checkMakerAmountLimits(liquidity.toInt128(), delta, maxAmt0In, maxAmt1In);

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(tickUpper);

        Capacity memory cap = calcCapacity(snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, liquidity);
        updateCapacity(cap, true);

        (uint24 initMr, uint24 liqMr, uint24 backstopMr) = modules.marginRatios.makerMarginRatios();
        positions[posId] = Position(delta, margin, liqMr, backstopMr, cumulatives.fundingX96);

        makerDetails[posId] = MakerDetails({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            lastLongUtilEarningsX96: cumulatives.longUtilEarningsX96,
            lastShortUtilEarningsX96: cumulatives.shortUtilEarningsX96,
            capacity: cap,
            lastCumlFunding: cumlFunding(tickLower, tickUpper, snap.tick)
        });

        (uint256 val, int256 pnl) = valPnl(delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, liquidity, snap.markPrice);
        require(isHealthy(margin.toInt256() + pnl, val, initMr), MarginRatioTooLow());

        depositMargin(margin);
        emit MakerOpened();
    }

    // Liquidity delta should be positive when adding liquidity and negative when removing; use 0 to collect fees.
    function adjustMaker(uint256 posId, int128 marginDelta, int128 liquidityDelta, uint256 amt0Limit, uint256 amt1Limit)
        external
    {
        require(_isApprovedOrOwner(msg.sender, posId), UnauthorizedCaller());

        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];
        require(maker.liquidity != 0, NonMakerPosition());

        Snapshot memory snap = accrue();

        (Delta delta, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, liquidityDelta);
        checkMakerAmountLimits(liquidityDelta, delta, amt0Limit, amt1Limit);

        (int256 feesAccrued,,) = makerFeesAccrued(pos, maker, snap.tick); // TODO: could split into funding and util
        pos.margin = (pos.margin.toInt256() + marginDelta + lpFees.toInt256() - feesAccrued).toUint256().toUint128();
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = cumulatives.fundingX96;
        
        maker.liquidity = (maker.liquidity.toInt128() + liquidityDelta).toUint256().toUint128();
        maker.lastLongUtilEarningsX96 = cumulatives.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = cumulatives.shortUtilEarningsX96;
        maker.lastCumlFunding = cumlFunding(maker.tickLower, maker.tickUpper, snap.tick);

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        Capacity memory cap = calcCapacity(snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, liquidityDelta.abs().toUint128());
        updateCapacity(cap, liquidityDelta > 0);

        if (pos.margin.toInt256() < INT_MIN_OPENING_MARGIN && marginDelta < 0) revert MarginTooLow();
        transferMargin(marginDelta, posId);

        if (maker.liquidity != 0) {
            (uint256 val, int256 pnl) = valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity, snap.markPrice);
            require(isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio), MarginRatioTooLow());

            positions[posId] = pos;
            makerDetails[posId] = maker;
            
            emit MakerAdjusted();
        } else {
            if (pos.delta.amount0() != 0) {
                (uint256 val, int256 pnl) = valPnl(pos.delta, snap.markPrice);
                (,pos.liqMarginRatio, pos.backstopMarginRatio) = modules.marginRatios.makerMarginRatios();
                require(isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio), MarginRatioTooLow());
            }
            settleMaker(posId, pos, maker.tickLower, maker.tickUpper, pos.margin);
        }

        refreshRatesAndEmas(snap.spots);
    }

    function liquidateMaker(uint256 posId, address liquidationFeeRecipient) external {
        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];
        require(maker.liquidity != 0, NonMakerPosition());

        Snapshot memory snap = accrue();

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        (uint256 val, int256 pnl) = valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity, snap.markPrice);
        (int256 feesAccrued,,) = makerFeesAccrued(pos, maker, snap.tick);
        int256 liqFeeAmt = val.fullMulDiv(modules.fees.liqFee(), E6).toInt256();

        (Delta delta, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, -maker.liquidity.toInt128());

        int256 netMargin = pos.margin.toInt256() + lpFees.toInt256() - feesAccrued - liqFeeAmt;
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = cumulatives.fundingX96;

        Capacity memory cap = calcCapacity(snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity);
        updateCapacity(cap, false);

        require(!isHealthy(netMargin + pnl, val, pos.liqMarginRatio), NotLiquidatable());

        if (netMargin < 0) {
            accountBadDebt(netMargin.abs());
            netMargin = 0;
        }
        settleMaker(posId, pos, maker.tickLower, maker.tickUpper, netMargin.toUint256());
        refreshRatesAndEmas(snap.spots);

        withdrawMargin(liqFeeAmt.toUint256(), liquidationFeeRecipient);
        emit MakerLiquidated();
    }

    function backstopMaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];
        require(maker.liquidity != 0, NonMakerPosition());

        Snapshot memory snap = accrue();

        (, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, 0);
        (int256 feesAccrued,,) = makerFeesAccrued(pos, maker, snap.tick);

        pos.margin = (pos.margin.toInt256() - lpFees.toInt256() - feesAccrued).toUint256().toUint128();
        pos.lastCumlFundingX96 = cumulatives.fundingX96;
        
        maker.lastCumlFunding = cumlFunding(maker.tickLower, maker.tickUpper, snap.tick);
        maker.lastLongUtilEarningsX96 = cumulatives.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = cumulatives.shortUtilEarningsX96;

        uint160 sqrtPriceL = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceU = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        uint256 mark = markPrice(snap.spots, snap.emas);
        (uint256 val, int256 pnl) = valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPriceL, sqrtPriceU, maker.liquidity, mark);

        require(!isHealthy(pos.margin.toInt256() + pnl, val, pos.backstopMarginRatio), NotLiquidatable());
        pos.margin = (pos.margin.toInt256() + marginIn.toInt256()).toUint256().toUint128();
        require(isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio), MarginRatioTooLow());

        positions[posId] = pos;
        makerDetails[posId] = maker;

        refreshRatesAndEmas(snap.spots);
        depositMargin(marginIn);
        _transfer(ownerOf(posId), positionRecipient, posId);
        emit MakerBackstopped();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* TAKER ACTIONS                                              */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function openTaker(address holder, uint128 margin, int256 perpDelta, uint256 amt1Limit)
        external
        returns (uint256 posId)
    {
        require(margin >= MIN_OPENING_MARGIN, MarginTooLow());
        require(perpDelta != 0, ZeroDelta());

        posId = mintPosition(holder);

        Snapshot memory snap = accrue();

        SwapResult memory sr = swap(perpDelta, snap);
        checkTakerAmountLimits(sr.delta, amt1Limit);

        updateOpenInterest(0, sr.delta.amount0());
        PricePair memory newSpots = PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        PricePair memory newEmas = refreshRatesAndEmas(newSpots);

        uint128 netMargin = (margin.toInt256() - sr.totalFeeAmt).toUint256().toUint128();
        (uint24 initMr, uint24 liquidationMr, uint24 backstopMr) = modules.marginRatios.takerMarginRatios();

        positions[posId] = Position(sr.delta, netMargin, liquidationMr, backstopMr, cumulatives.fundingX96);
        takerDetails[posId] = TakerDetails(cumulatives.longUtilPaymentsX96, cumulatives.shortUtilPaymentsX96);

        (uint256 val, int256 pnl) = valPnl(sr.delta, markPrice(newSpots, newEmas));
        require(isHealthy(netMargin.toInt256() + pnl, val, initMr), MarginRatioTooLow());

        depositMargin(netMargin + sr.lpFeeAmt);
        emit TakerOpened();
    }

    function adjustTaker(uint256 posId, int128 marginDelta, int256 perpDelta, uint256 amt1Limit) external {
        require(_isApprovedOrOwner(msg.sender, posId), UnauthorizedCaller());
        require(makerDetails[posId].liquidity == 0, NonTakerPosition());

        Position memory pos = positions[posId];
        TakerDetails memory taker = takerDetails[posId];
        
        Snapshot memory snap = accrue();

        SwapResult memory sr = swap(perpDelta, snap);
        checkTakerAmountLimits(sr.delta, amt1Limit);

        Delta netDelta = pos.delta + sr.delta;
        updateOpenInterest(pos.delta.amount0(), netDelta.amount0());
        PricePair memory newSpots = PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        PricePair memory newEmas = refreshRatesAndEmas(newSpots);

        (int256 accruedFees,,) = takerFeesAccrued(pos, taker, cumulatives);
        int256 netMargin = pos.margin.toInt128() + marginDelta - accruedFees - sr.totalFeeAmt;
        
        pos.delta = netDelta;
        pos.lastCumlFundingX96 = cumulatives.fundingX96;
        taker = TakerDetails(cumulatives.longUtilPaymentsX96, cumulatives.shortUtilPaymentsX96);

        if (marginDelta < 0 && netMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        transferMargin(marginDelta, posId);

        if (pos.delta.amount0() != 0) {
            require(netMargin >= 0, NegativeMargin());
            pos.margin = netMargin.toUint256().toUint128();

            (uint256 val, int256 pnl) = valPnl(netDelta, markPrice(newSpots, newEmas));
            require(isHealthy(netMargin + pnl, val, pos.liqMarginRatio), MarginRatioTooLow());

            positions[posId] = pos;
            takerDetails[posId] = taker;
            emit TakerAdjusted();
        } else {
            int256 equity = pos.margin.toInt256() + netDelta.amount1();
            require(equity >= 0, NegativeEquity());
            closeTaker(posId, equity.toUint256());
            emit TakerClosed();
        }
    }

    function liquidateTaker(uint256 posId, address liquidationFeeRecipient) external {
        require(_exists(posId), PositionDoesNotExist());
        require(makerDetails[posId].liquidity == 0, NonTakerPosition());

        Position memory pos = positions[posId];
        TakerDetails memory taker = takerDetails[posId];
        
        Snapshot memory snap = accrue();
        SwapResult memory sr = swap(-pos.delta.amount0(), snap);

        updateOpenInterest(pos.delta.amount0(), 0);
        PricePair memory newSpots = PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        PricePair memory newEmas = refreshRatesAndEmas(newSpots);

        (uint256 val, int256 pnl) = valPnl(pos.delta, markPrice(newSpots, newEmas));
        (int256 accruedFees,,) = takerFeesAccrued(pos, taker, cumulatives);
        int256 liqFeeAmt = val.fullMulDiv(modules.fees.liqFee(), E6).toInt256();
        int256 netMargin = pos.margin.toInt128() - accruedFees - sr.totalFeeAmt - liqFeeAmt;

        require(!isHealthy(netMargin + pnl, val, pos.liqMarginRatio), NotLiquidatable());

        Delta netDelta = pos.delta - sr.delta;
        int256 equity = netMargin + netDelta.amount1();
        if (equity < 0) {
            accountBadDebt(equity.abs());
            equity = 0;
        }
        closeTaker(posId, equity.toUint256());

        withdrawMargin(liqFeeAmt.toUint256(), liquidationFeeRecipient);
        emit TakerLiquidated();
    }

    function backstopTaker(uint256 posId, uint128 marginIn, address positionRecipient) external {
        require(_exists(posId), PositionDoesNotExist());
        require(makerDetails[posId].liquidity == 0, NonTakerPosition());

        Position memory pos = positions[posId];
        TakerDetails memory taker = takerDetails[posId];

        Snapshot memory snap = accrue();

        (int256 accruedFees,,) = takerFeesAccrued(pos, taker, cumulatives);
        int256 netMargin = pos.margin.toInt256() - accruedFees;
        pos.lastCumlFundingX96 = cumulatives.fundingX96;
        taker = TakerDetails(cumulatives.longUtilPaymentsX96, cumulatives.shortUtilPaymentsX96);

        (uint256 val, int256 pnl) = valPnl(pos.delta, markPrice(snap.spots, snap.emas));

        require(!isHealthy(netMargin + pnl, val, pos.backstopMarginRatio), NotLiquidatable());
        pos.margin = (netMargin + marginIn.toInt256()).toUint256().toUint128();
        require(isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio), MarginRatioTooLow());

        positions[posId] = pos;
        takerDetails[posId] = taker;

        refreshRatesAndEmas(snap.spots);
        depositMargin(marginIn);
        _transfer(ownerOf(posId), positionRecipient, posId);
        emit TakerBackstopped();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* RATE ACCRUAL                                               */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function refreshRatesAndEmas(PricePair memory newSpots) internal returns (PricePair memory newEmas) {
        Rates memory newRates;
        uint256 dt = block.timestamp - newRates.lastTouch;
        newRates.lastTouch = block.timestamp.toUint40();

        OpenInterest memory oi = openInterest;
        Capacity memory cap = capacity;
        uint24 longUtil = cap.long == 0 ? type(uint24).max : oi.long.fullMulDiv(E6, cap.long).toUint24();
        uint24 shortUtil = cap.short == 0 ? type(uint24).max : oi.short.fullMulDiv(E6, cap.short).toUint24();

        (newRates.longUtilFeePerDay, newRates.shortUtilFeePerDay) = modules.fees.utilFees(longUtil, shortUtil);
        newRates.fundingPerDay = modules.funding.funding(newSpots.ammPrice, newSpots.index, emas.ammPrice, emas.index);
        rates = newRates;

        emas = newEmas = calcEmas(newSpots, dt);
    }

    function calcEmas(PricePair memory spotObs, uint256 dt) public view returns (PricePair memory currentEmas) {
        if (dt == 0) return emas;

        // alpha = e^(-dt/tau)
        uint256 alpha = (-dt.divWad(EMA_WINDOW).toInt256()).expWad().toUint256();

        // newEma = (lastEma * alpha) + (obs * [1 - alpha])
        currentEmas.ammPrice = ((emas.ammPrice * alpha + spotObs.ammPrice * (WAD - alpha)) / WAD).toUint128();
        currentEmas.index = ((emas.index * alpha + spotObs.index * (WAD - alpha)) / WAD).toUint128();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* ACCOUNTING & RISK                                          */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function checkMakerAmountLimits(int128 liqDelta, Delta delta, uint256 amt0Limit, uint256 amt1Limit) internal pure {
        if (liqDelta > 0) {
            require(delta.amount1().abs() <= amt1Limit && delta.amount0().abs() <= amt0Limit, MaxAmtExceeded());
        } else if (liqDelta < 0) {
            require(delta.amount1().abs() >= amt1Limit && delta.amount0().abs() >= amt0Limit, MinAmtUnmet());
        }
    }

    function checkTakerAmountLimits(Delta delta, uint256 amt1Limit) internal pure {
        if (delta.amount0() > 0) require(delta.amount1().abs() <= amt1Limit, MaxAmtExceeded());
        else if (delta.amount0() < 0) require(delta.amount1().abs() >= amt1Limit, MinAmtUnmet());
    }

    function modifyLiq(uint256 posId, int24 tickLower, int24 tickUpper, int128 liquidityDelta)
        internal
        returns (Delta delta, uint256 lpFees)
    {
        LiqParams memory params = LiqParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(MODIFY_LIQUIDITY, abi.encode(params)));
        (Delta totalDelta, Delta feeDelta) = abi.decode(encodedDelta, (Delta, Delta));

        delta = totalDelta - feeDelta;
        lpFees = feeDelta.amount1().toUint256();
    }

    function swap(int256 perpDelta, Snapshot memory snap) internal returns (SwapResult memory sr) {
        bool zfo = perpDelta < 0;

        SwapParams memory params = SwapParams(zfo, perpDelta, zfo ? UNI_MIN_SQRT_PRICE : UNI_MAX_SQRT_PRICE);
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(SWAP, abi.encode(params)));
        sr.delta = abi.decode(encodedDelta, (Delta));

        require(sr.delta.amount0() == perpDelta, InsufficientLiquidityToFill());

        int24 tick;
        uint160 sqrtAmmPrice;
        (tick, sqrtAmmPrice, sr.ammPrice) = state();

        crossTicks(snap.tick, tick, zfo);

        (uint256 sqrtMin, uint256 sqrtMax) = modules.priceImpact
            .sqrtPriceBounds(snap.spots.ammPrice, snap.spots.index, snap.emas.ammPrice, snap.emas.index);
        require(sqrtAmmPrice >= sqrtMin && sqrtAmmPrice <= sqrtMax, PriceImpactTooHigh());

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = modules.fees.fees();
        uint256 volume = sr.delta.amount1().abs();

        sr.lpFeeAmt = volume.fullMulDivUp(lpFee, E6);
        POOL_MANAGER.unlock(abi.encode(DONATE, abi.encode(sr.lpFeeAmt)));

        uint256 protocolFeeAmt = volume.fullMulDiv(protocolFee, E6);
        uint256 creatorFeeAmt = volume.fullMulDivUp(creatorFee, E6);
        uint256 insuranceFeeAmt = volume.fullMulDivUp(insuranceFee, E6);
        
        FeeFund memory _feeFund = feeFund;
        _feeFund.protocolFees += socializeLoss(protocolFeeAmt).toUint80();
        _feeFund.creatorFees += socializeLoss(creatorFeeAmt).toUint80();
        _feeFund.insurance += creditInsurance(insuranceFeeAmt).toUint80();
        feeFund = _feeFund;

        sr.totalFeeAmt = (sr.lpFeeAmt + protocolFeeAmt + creatorFeeAmt + insuranceFeeAmt).toInt256();
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        require(posVal != 0, PositionValueTooLow());
        uint256 marginRatio = equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal);
        return marginRatio >= refMr;
    }

    function calcCapacity(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        internal
        pure
        returns (Capacity memory cap)
    {
        if (liquidity == 0) return cap;

        if (sqrtAmmPrice <= sqrtPriceLower) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtAmmPrice, sqrtPriceUpper, liquidity).toUint128();
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtAmmPrice, liquidity).toUint128();
        } else {
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        }
    }

    function checkUtilization(OpenInterest memory oi, Capacity memory cap) internal pure {
        if (oi.long > cap.long) revert LongUtilizationExceeded();
        if (oi.short > cap.short) revert ShortUtilizationExceeded();
    }

    function updateOpenInterest(int128 oldPerpDelta, int128 newPerpDelta) internal {
        OpenInterest memory oi = openInterest;

        if (oldPerpDelta > 0) oi.long -= oldPerpDelta.abs().toUint128();
        else if (oldPerpDelta < 0) oi.short -= oldPerpDelta.abs().toUint128();

        if (newPerpDelta > 0) oi.long += newPerpDelta.abs().toUint128();
        else if (newPerpDelta < 0) oi.short += newPerpDelta.abs().toUint128();

        checkUtilization(oi, capacity);
        openInterest = oi;
    }

    function creditInsurance(uint256 originalAmt) internal returns (uint256 remainingAmt) {
        if (originalAmt == 0) return 0;

        uint256 debt = solvencyState.badDebt;
        if (debt == 0) return originalAmt;

        uint256 debtPayment = originalAmt > debt ? debt : originalAmt;
        solvencyState.badDebt = (debt - debtPayment).toUint128();

        remainingAmt = originalAmt - debtPayment;
    }

    function accountBadDebt(uint256 badDebt) internal {
        uint256 insurance = feeFund.insurance;
        if (badDebt <= insurance) {
            feeFund.insurance -= badDebt.toUint80();
            return;
        }

        feeFund.insurance = 0;
        solvencyState.badDebt += (badDebt - insurance).toUint128();
    }

    function socializeLoss(uint256 originalAmt) internal returns (uint256 remainingAmt) {
        if (originalAmt == 0) return 0;

        SolvencyState memory solvency = solvencyState;
        uint256 debt = solvency.badDebt;
        uint256 margin = solvency.totalMargin;

        if (debt == 0) return originalAmt;
        require(margin != 0, NoSystemFunds());

        uint256 fee = debt >= margin ? originalAmt : originalAmt.fullMulDivUp(debt, margin);
        if (fee > debt) fee = debt;

        solvencyState.badDebt -= fee.toUint128();
        return originalAmt - fee;
    }

    // TODO: fix
    // TODO: this should also update totalMargin
    function settleMaker(
        uint256 posId,
        Position memory pos,
        int24 tickLower,
        int24 tickUpper,
        uint256 netMargin
    ) internal {
        if (!isTickInitialized(tickLower)) delete ticks[tickLower];
        if (!isTickInitialized(tickUpper)) delete ticks[tickUpper];

        if (pos.delta.amount0() != 0) {
            positions[posId] = pos;
            takerDetails[posId] = TakerDetails(cumulatives.longUtilPaymentsX96, cumulatives.shortUtilPaymentsX96);
            updateOpenInterest(0, pos.delta.amount0());
            emit MakerConvertedToTaker();
        } else {
            withdrawMargin(netMargin, ownerOf(posId));
            _burn(posId);
            delete positions[posId];
            emit MakerClosed();
        }
        delete makerDetails[posId];
    }

    function closeTaker(uint256 posId, uint256 equity) internal {
        withdrawMargin(equity, ownerOf(posId));
        _burn(posId);
        delete positions[posId];
        delete takerDetails[posId];
    }

    function valPnl(Delta delta, uint160 sqrtAmmP, uint160 sqrtPriceL, uint160 sqrtPriceU, uint128 liq, uint256 markP)
        internal
        pure
        returns (uint256 posVal, int256 unrealizedPnl)
    {
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmmP, sqrtPriceL, sqrtPriceU, liq);

        uint256 liquidityVal = perps.fullMulDivN(markP, Q96_RES) + usd;
        posVal = delta.amount0().abs().fullMulDivN(markP, Q96_RES) + delta.amount1().abs();
        unrealizedPnl = liquidityVal.toInt256() - posVal.toInt256();
    }

    function valPnl(Delta delta, uint256 markP)
        internal
        pure
        returns (uint256 posVal, int256 unrealizedPnl)
    {
        int256 perpVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false);
        posVal = perpVal.abs();
        unrealizedPnl = perpVal + delta.amount1();
    }

    /// @notice Calculates the funding payment of an open maker or taker position.
    /// @dev This should be called after cumulative funding is updated to account for the time passed since the last update. If
    /// `payment` is positive, then that amount is paid by the holder. If negative, that amount is sent to the holder.
    // The base funding payment is position size multiplied by funding accrued per perp since entry. Perp delta is
    // negative for shorts, so payment signage is corrected. Maker perp delta is always <= 0 since perps are sent in.
    // For makers, funding uses the amount of perps sent and received over time as position size.
    // i.e. funding for a maker's remaining inventory over time minus funding for starting inventory (payment is <= 0)
    function makerFeesAccrued(Position memory pos, MakerDetails memory maker, int24 tick)
        internal
        view
        returns (int256 total, int256 funding, int256 utilRewards)
    {
        int256 baseFunding = pos.delta.amount0().sFullMulDiv(cumulatives.fundingX96 - pos.lastCumlFundingX96, Q96, true);

        uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory _cumlFunding = cumlFunding(maker.tickLower, maker.tickUpper, tick);

        // Calculating funding below the maker's range:
        // get the amount of perps held by the maker when price is below the maker's range. Recall that makers sell off
        // usd and buy perps for downward price moves, so they hold their max perp amount when price is below the range
        uint256 perpAmtBelow = LiqAmts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, maker.liquidity);

        // calculate funding accrued per perp held while price was below the range since entry and multiply by the
        // number of perps held by this position when price is below range
        int256 deltaCumlFundingBelowX96 = _cumlFunding.belowX96 - maker.lastCumlFunding.belowX96;
        int256 fundingBelow = perpAmtBelow.toInt256().sFullMulDiv(deltaCumlFundingBelowX96, Q96, true);

        // Calculating funding within the maker's range:
        // recall that liquidity * (1 / √mark — 1 / √upper) is the amount of perp contracts held by the maker when
        // price = mark. We must multiply this by the funding accrued per perp since entry (delta cumulatives) to get
        // the funding owed while price was within the range: liquidity * funding * (1 / √mark — 1 / √upper). This
        // can be represented as liquidity * (funding / √mark — funding / √upper)

        // Ignoring liquidity, first part of the second term (funding / √mark) is just ΔcumlFundingDivSqrtPWithinX96
        int256 fundingDivSqrtAmmPriceX96 =
            _cumlFunding.divSqrtPriceWithinX96 - maker.lastCumlFunding.divSqrtPriceWithinX96;

        // For the second term, since sqrt upper is constant, we can take ΔcumlFundingWithinX96 and divide by sqrt upper
        int256 deltaCumlFundingWithinX96 = _cumlFunding.withinX96 - maker.lastCumlFunding.withinX96;
        int256 fundingDivSqrtUpperX96 = deltaCumlFundingWithinX96.sFullMulDiv(INT_Q96, sqrtUpperX96, false);

        // (1 / √mark — 1 / √upper)
        int256 rangeComponentX96 = fundingDivSqrtAmmPriceX96 - fundingDivSqrtUpperX96;

        // liquidity * (1 / √mark — 1 / √upper)
        int256 fundingWithin = maker.liquidity.toInt256().sFullMulDiv(rangeComponentX96, Q96, true);

        funding = baseFunding + fundingBelow + fundingWithin;
        utilRewards = ((cumulatives.longUtilEarningsX96 - maker.lastLongUtilEarningsX96)
                .fullMulDiv(maker.capacity.long, Q96)
                + (cumulatives.shortUtilEarningsX96 - maker.lastShortUtilEarningsX96)
                .fullMulDiv(maker.capacity.short, Q96))
        .toInt256();
        total = funding - utilRewards;
    }

    function takerFeesAccrued(Position memory pos, TakerDetails memory taker, Cumulatives memory newCumls)
        internal
        pure
        returns (int256 total, int256 funding, uint256 utilFee)
    {
        int256 perpDelta = pos.delta.amount0();

        funding = perpDelta.sFullMulDiv(newCumls.fundingX96 - pos.lastCumlFundingX96, Q96, true);
        if (perpDelta > 0) {
            utilFee = perpDelta.abs().fullMulDivUp(newCumls.longUtilPaymentsX96 - taker.lastLongUtilPaymentsX96, Q96);
        } else if (perpDelta < 0) {
            utilFee = perpDelta.abs().fullMulDivUp(newCumls.shortUtilPaymentsX96 - taker.lastShortUtilPaymentsX96, Q96);
        }

        total = funding + utilFee.toInt256();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* UNISWAP CALLBACK                                           */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata data) external returns (bytes memory encodedDelta) {
        require(msg.sender == address(POOL_MANAGER), NotPoolManager());

        // decode action to take and related encoded params to input
        (uint8 action, bytes memory encodedParams) = abi.decode(data, (uint8, bytes));

        // use specified action to decode params and call the corresponding function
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

        // with delta > 0, PoolManager owes this contract delta ERC6909 tokens
        // use up the positive delta by minting the same amount of ERC6909 tokens to this contract
        // with delta < 0, this contract owes |delta| ERC6909 tokens to PoolManager
        // clear the negative delta by burning the same amount of this contract's ERC6909 tokens
        if (currency0Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_0.toId(), currency0Delta.toUint256());
        else if (currency0Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_0.toId(), (-currency0Delta).toUint256());

        if (currency1Delta > 0) POOL_MANAGER.mint(address(this), CURRENCY_1.toId(), currency1Delta.toUint256());
        else if (currency1Delta < 0) POOL_MANAGER.burn(address(this), CURRENCY_1.toId(), (-currency1Delta).toUint256());

        return action == MODIFY_LIQUIDITY ? abi.encode(balanceDelta, feeDelta) : abi.encode(balanceDelta);
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* TICK FUNDING ACCOUNTING                                    */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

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
            ticks[tick].cumlFundingOppX96 = cumulatives.fundingX96;
            ticks[tick].cumlFundingDivSqrtPOppX96 = cumulatives.fundingDivSqrtPX96;
        }
        // otherwise, the tick's values are kept zeroed to represent 0 growth above the tick
    }

    /// @notice Crosses all initialized ticks from a starting tick to an ending tick
    /// @dev Call this when sqrt price moves. Starting tick is assumed to already have been crossed, so it wont be
    /// crossed again. Ending tick will be crossed
    /// @param startingTick The starting tick
    /// @param endingTick The ending tick
    function crossTicks(int24 startingTick, int24 endingTick, bool zeroForOne) internal {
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
                    tickInfo.cumlFundingOppX96 = cumulatives.fundingX96 - tickInfo.cumlFundingOppX96;
                    tickInfo.cumlFundingDivSqrtPOppX96 =
                        cumulatives.fundingDivSqrtPX96 - tickInfo.cumlFundingDivSqrtPOppX96;
                }
                // if going downward, we decrement to move past the tick so we don't cross it again
                if (zeroForOne) tick--;
            }
        }
    }

    function cumlFunding(int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (MakerFunding memory makerFunding)
    {
        TickInfo storage tickLower = ticks[lowerTick];
        TickInfo storage tickUpper = ticks[upperTick];

        int256 cumlFundingDivSqrtPBelowLowerX96; // cumlFundingDivSqrtPX96 below lower tick
        int256 cumlFundingBelowUpperX96; // cumlFundingX96 below upper tick
        int256 cumlFundingDivSqrtPBelowUpperX96; // cumlFundingDivSqrtPX96 below upper tick

        if (currentTick >= lowerTick) {
            // if current tick above lowertick, then stored values represent cumulative funding below it
            makerFunding.belowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = tickLower.cumlFundingDivSqrtPOppX96;
        } else {
            // otherwise, we derive cumulative funding on the same side of the lower tick by taking the current global
            // cumulative and subtracting updates that happened above it
            makerFunding.belowX96 = cumulatives.fundingX96 - tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = cumulatives.fundingDivSqrtPX96 - tickLower.cumlFundingDivSqrtPOppX96;
        }

        if (currentTick >= upperTick) {
            // if current tick above upper tick, then stored values represent cumulative funding below it
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = tickUpper.cumlFundingDivSqrtPOppX96;
        } else {
            // otherwise, we derive cumulative funding on the same side of the upper tick by taking the current global
            // cumulative and subtracting updates that happened above it
            cumlFundingBelowUpperX96 = cumulatives.fundingX96 - tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = cumulatives.fundingDivSqrtPX96 - tickUpper.cumlFundingDivSqrtPOppX96;
        }

        // we can take cumulative funding below the upper tick and subtract the cumulative funding below the lower tick
        // to get the cumulative funding only within the range
        makerFunding.withinX96 = cumlFundingBelowUpperX96 - makerFunding.belowX96;
        makerFunding.divSqrtPriceWithinX96 = cumlFundingDivSqrtPBelowUpperX96 - cumlFundingDivSqrtPBelowLowerX96;
    }

    /// @notice Returns the next initialized tick contained in the same word (or adjacent word) as the tick that is
    /// either
    /// to the left (less than or equal to) or right (greater than) of the given tick
    /// @param tick The starting tick
    /// @param lte Whether to search for the next initialized tick to the left (less than or equal to the starting tick)
    /// @return next The next initialized or uninitialized tick up to 256 ticks away from the current tick
    /// @return initialized Whether the next tick is initialized, as the function only searches within up to 256 ticks
    function nextInitializedTickWithinOneWord(int24 tick, bool lte)
        internal
        view
        returns (int24 next, bool initialized)
    {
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

    // TODO: rename section
    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* HELPERS                                                    */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function mintPosition(address holder) internal returns (uint256 posId) {
        posId = nextPosId++;
        _mint(holder, posId);
    }

    function state() internal view returns (int24 tick, uint160 sqrtAmmPriceX96, uint128 ammPriceX96) {
        (sqrtAmmPriceX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        ammPriceX96 = sqrtAmmPriceX96.fullMulDivN(sqrtAmmPriceX96, Q96_RES).toUint128();
    }

    function markPrice(PricePair memory _spots, PricePair memory _emas) internal view returns (uint256) {
        return modules.pricing.fairPrice(_spots.ammPrice, _spots.index, _emas.ammPrice, _emas.index);
    }

    function updateCapacity(Capacity memory cap, bool add) internal {
        Capacity memory nextCapacity = capacity;
        if (add) {
            nextCapacity.long += cap.long;
            nextCapacity.short += cap.short;
        } else {
            nextCapacity.long -= cap.long;
            nextCapacity.short -= cap.short;
        }
        capacity = nextCapacity;
        checkUtilization(openInterest, nextCapacity);
    }

    function depositMargin(uint256 margin) internal {
        solvencyState.totalMargin += margin.toUint128();
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
    }

    function withdrawMargin(uint256 margin, address to) internal {
        solvencyState.totalMargin -= margin.toUint128();
        SafeTransferLib.safeTransfer(USDC, to, socializeLoss(margin));
    }

    function transferMargin(int128 marginDelta, uint256 posId) internal {
        if (marginDelta > 0) depositMargin(marginDelta.abs());
        else if (marginDelta < 0) withdrawMargin(marginDelta.abs(), ownerOf(posId));
    }
}
