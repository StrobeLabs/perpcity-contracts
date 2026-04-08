// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./libraries/Constants.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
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
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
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

contract Perp is IPerp, IUnlockCallback, ERC721 {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    IPerpFactory public immutable PERP_FACTORY;

    IBeacon public immutable BEACON;
    IFees public immutable FEES;
    IFunding public immutable FUNDING;
    IPricing public immutable PRICING;
    IPriceImpact public immutable PRICE_IMPACT;
    IMarginRatios public immutable MARGIN_RATIOS;

    uint256 public immutable EMA_WINDOW;

    PoolId public immutable POOL_ID;
    Currency public immutable CURRENCY_0;
    Currency public immutable CURRENCY_1;

    address public feeRecipient;

    uint256 public nextPosId = 1;
    mapping(uint256 => Position) public positions;
    mapping(uint256 => MakerDetails) public makerDetails;
    mapping(uint256 => TakerDetails) public takerDetails;

    FeeFund public feeFund;
    LossState public lossState;
    OpenInterest public openInterest;
    Capacity public capacity;
    Rates public rates;
    Cumulatives public cumulatives;

    mapping(int24 => TickInfo) public ticks;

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
        address _feeRecipient,
        string memory name_,
        string memory symbol_,
        uint128 beaconIndexX96,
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
        feeRecipient = _feeRecipient;
        _name = name_;
        _symbol = symbol_;

        (CURRENCY_0, CURRENCY_1) = (_poolKey.currency0, _poolKey.currency1);
        POOL_ID = _poolKey.toId();

        rates = Rates({
            emaIndexX96: beaconIndexX96,
            emaAmmPriceX96: beaconIndexX96,
            fundingPerDay: 0,
            longUtilFeePerDay: 0,
            shortUtilFeePerDay: 0,
            lastTouch: block.timestamp.toUint64()
        });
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
    /* VIEW                                                       */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(CURRENCY_0, CURRENCY_1, 0, TICK_SPACING, NULL_HOOKS);
    }

    function state() public view returns (int24 tick, uint160 sqrtAmmPriceX96, uint256 ammPriceX96) {
        (sqrtAmmPriceX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, POOL_ID);
        ammPriceX96 = sqrtAmmPriceX96.fullMulDivN(sqrtAmmPriceX96, Q96_RES);
    }

    function withdrawalFeeRate() public view returns (uint256 rate) {
        uint256 debt = lossState.badDebt;
        if (debt == 0) return 0;

        uint256 funds = lossState.totalMargin;
        if (funds == 0) return E6;
        rate = debt.fullMulDiv(E6, funds);
        if (rate > E6) rate = E6;
    }

    function previewAccrual() public view returns (Snapshot memory snap, Cumulatives memory newCumulatives) {
        (snap.tick, snap.sqrtAmmPriceX96, snap.ammPriceX96) = state();
        snap.indexX96 = BEACON.index();

        Rates memory _rates = rates;
        uint256 dt = block.timestamp - _rates.lastTouch;
        uint256 dtDaysX96 = dt.fullMulDiv(Q96, INTERVAL);
        (snap.emaAmmPriceX96, snap.emaIndexX96) =
            emas(_rates.emaAmmPriceX96, _rates.emaIndexX96, snap.ammPriceX96, snap.indexX96, dt);
        uint256 markPriceX96 = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);

        int256 fundingAccruedX96 = sFullMulDiv(_rates.fundingPerDay, dtDaysX96.toInt256(), WAD, false);
        Cumulatives memory current = cumulatives;
        newCumulatives.fundingX96 = current.fundingX96 + fundingAccruedX96;
        newCumulatives.fundingDivSqrtPX96 =
            current.fundingDivSqrtPX96 + sFullMulDiv(fundingAccruedX96, INT_Q96, snap.sqrtAmmPriceX96, false);
        newCumulatives.longUtilFeePaymentsX96 =
            current.longUtilFeePaymentsX96 + _rates.longUtilFeePerDay.fullMulDivUp(dtDaysX96 * markPriceX96, Q96);
        newCumulatives.shortUtilFeePaymentsX96 =
            current.shortUtilFeePaymentsX96 + _rates.shortUtilFeePerDay.fullMulDivUp(dtDaysX96 * markPriceX96, Q96);
        newCumulatives.longUtilFeeEarningsX96 = current.longUtilFeeEarningsX96;
        newCumulatives.shortUtilFeeEarningsX96 = current.shortUtilFeeEarningsX96;

        OpenInterest memory oi = openInterest;
        Capacity memory cap = capacity;
        if (oi.long != 0 && cap.long != 0) {
            uint256 totalLongUtilFees =
                _rates.longUtilFeePerDay.fullMulDiv(dtDaysX96 * markPriceX96, Q96).fullMulDiv(oi.long, Q96);
            newCumulatives.longUtilFeeEarningsX96 += totalLongUtilFees.fullMulDiv(Q96, cap.long);
        }
        if (oi.short != 0 && cap.short != 0) {
            uint256 totalShortUtilFees =
                _rates.shortUtilFeePerDay.fullMulDiv(dtDaysX96 * markPriceX96, Q96).fullMulDiv(oi.short, Q96);
            newCumulatives.shortUtilFeeEarningsX96 += totalShortUtilFees.fullMulDiv(Q96, cap.short);
        }
    }

    function unrealizedMakerValues(uint256 posId)
        external
        view
        returns (int256 equity, uint256 posVal, uint256 marginRatio, int256 funding, int256 pnl, int256 lpFees)
    {
        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];
        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();

        uint256 fairPrice = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);

        int256 total;
        int256 utilRewards;
        (total, funding, utilRewards) = makerFeesAccrued(pos, maker, snap.tick, newCumulatives);
        pnl = makerUnrealizedPnl(pos, maker, fairPrice, snap.sqrtAmmPriceX96);

        (, uint256 feeGrowthInside1X128) =
            StateLibrary.getFeeGrowthInside(POOL_MANAGER, POOL_ID, maker.tickLower, maker.tickUpper);
        (,, uint256 feeGrowthInside1LastX128) = StateLibrary.getPositionInfo(
            POOL_MANAGER, POOL_ID, address(this), maker.tickLower, maker.tickUpper, bytes32(posId)
        );
        lpFees = (feeGrowthInside1X128 - feeGrowthInside1LastX128).fullMulDiv(maker.liquidity.toUint256(), Q128)
            .toInt256() + utilRewards;

        equity = pos.margin + pnl + lpFees - funding;
        posVal = positionValue(pos.delta, fairPrice, true);
        marginRatio = equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal);
    }

    function unrealizedTakerValues(uint256 posId)
        public
        view
        returns (int256 equity, uint256 posVal, uint256 marginRatio, int256 funding, int256 pnl)
    {
        Position memory pos = positions[posId];
        TakerDetails memory taker = takerDetails[posId];
        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();

        uint256 fairPrice = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);

        int256 total;
        (total, funding,) = takerFeesAccrued(pos, taker, newCumulatives);
        pnl = takerUnrealizedPnl(pos, fairPrice);

        equity = pos.margin + pnl - total;
        posVal = positionValue(pos.delta, fairPrice, false);
        marginRatio = equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal);
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* FEE RECIPIENT ACTIONS                                      */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function setFeeRecipient(address _feeRecipient) external {
        require(msg.sender == feeRecipient, CallerNotFeeRecipient());
        feeRecipient = _feeRecipient;
    }

    function collectFees(address recipient) external {
        require(msg.sender == feeRecipient, CallerNotFeeRecipient());
        SafeTransferLib.safeTransfer(USDC, recipient, feeFund.uncollectedFees);
        feeFund.uncollectedFees = 0;
    }

    function donate(uint128 amount) external {
        creditInsurance(amount);
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
    }

    function touch() external returns (Snapshot memory snap) {
        (snap, cumulatives) = previewAccrual();
        refreshRates(snap.ammPriceX96, snap.indexX96);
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
        require(holder != address(0), InvalidHolder());
        require(margin >= MIN_OPENING_MARGIN, MarginTooLow());
        require(liquidity != 0, LiquidityTooLow());
        require(tickLower >= MIN_TICK && tickUpper <= MAX_TICK, TicksOutOfBounds());

        posId = nextPosId++;
        _mint(holder, posId);

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;

        if (!isTickInitialized(tickLower)) initTick(tickLower, snap.tick);
        if (!isTickInitialized(tickUpper)) initTick(tickUpper, snap.tick);

        (Delta delta,) = modifyLiq(posId, tickLower, tickUpper, liquidity.toInt128());
        checkMakerAmountLimits(liquidity.toInt128(), delta, maxAmt0In, maxAmt1In);

        (uint24 initMarginRatio, uint24 liqMarginRatio, uint24 backstopMarginRatio) = MARGIN_RATIOS.makerMarginRatios();
        MakerFunding memory makerCumlFunding = cumlFunding(tickLower, tickUpper, snap.tick, newCumulatives);
        (uint128 longSupport, uint128 shortSupport) =
            makerSupports(snap.sqrtAmmPriceX96, tickLower, tickUpper, liquidity);

        Position memory pos =
            Position(delta, margin.toInt128(), liqMarginRatio, backstopMarginRatio, newCumulatives.fundingX96);
        MakerDetails memory maker = MakerDetails({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity.toInt128(),
            longSupport: longSupport,
            shortSupport: shortSupport,
            lastLongUtilFeeEarningsX96: newCumulatives.longUtilFeeEarningsX96,
            lastShortUtilFeeEarningsX96: newCumulatives.shortUtilFeeEarningsX96,
            lastCumlFunding: makerCumlFunding
        });

        uint256 fairPrice = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
        int256 unrealizedPnl = makerUnrealizedPnl(pos, maker, fairPrice, snap.sqrtAmmPriceX96);
        uint256 posVal = positionValue(pos.delta, fairPrice, true);
        require(isHealthy(margin.toInt128(), unrealizedPnl, posVal, initMarginRatio), MarginRatioTooLow());

        capacity.long += longSupport;
        capacity.short += shortSupport;
        refreshRates(snap.ammPriceX96, snap.indexX96);

        positions[posId] = pos;
        makerDetails[posId] = maker;
        lossState.totalMargin += margin;

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
        emit MakerOpened();
    }

    // Liquidity delta should be positive when adding liquidity and negative when removing; use 0 to collect fees.
    function adjustMaker(uint256 posId, int128 marginDelta, int128 liquidityDelta, uint256 amt0Limit, uint256 amt1Limit)
        external
    {
        require(_isApprovedOrOwner(msg.sender, posId), UnauthorizedCaller());

        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];
        require(maker.liquidity != 0, PositionDoesNotExist());

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;

        (Delta delta, Delta feeDelta) = modifyLiq(posId, maker.tickLower, maker.tickUpper, liquidityDelta);
        checkMakerAmountLimits(liquidityDelta, delta, amt0Limit, amt1Limit);

        int256 lpFees = feeDelta.amount1();
        (int256 feesAccrued,,) = makerFeesAccrued(pos, maker, snap.tick, newCumulatives);
        pos.margin += (marginDelta + lpFees - feesAccrued).toInt128();

        pos.delta = pos.delta + delta - feeDelta;
        pos.lastCumlFundingX96 = newCumulatives.fundingX96;
        int128 oldLiquidity = maker.liquidity;
        maker.liquidity = oldLiquidity + liquidityDelta;
        maker.lastCumlFunding = cumlFunding(maker.tickLower, maker.tickUpper, snap.tick, newCumulatives);
        maker.lastLongUtilFeeEarningsX96 = newCumulatives.longUtilFeeEarningsX96;
        maker.lastShortUtilFeeEarningsX96 = newCumulatives.shortUtilFeeEarningsX96;

        if (liquidityDelta > 0) {
            (uint128 addedLongSupport, uint128 addedShortSupport) = makerSupports(
                snap.sqrtAmmPriceX96, maker.tickLower, maker.tickUpper, liquidityDelta.toUint256().toUint128()
            );
            maker.longSupport += addedLongSupport;
            maker.shortSupport += addedShortSupport;
            capacity.long += addedLongSupport;
            capacity.short += addedShortSupport;
        } else if (liquidityDelta < 0) {
            (
                uint128 removedLongSupport,
                uint128 removedShortSupport,
                uint128 remainingLongSupport,
                uint128 remainingShortSupport
            ) = removeMakerSupport(maker, oldLiquidity.abs().toUint128(), maker.liquidity.abs().toUint128());
            maker.longSupport = remainingLongSupport;
            maker.shortSupport = remainingShortSupport;
            Capacity memory nextCapacity = capacity;
            nextCapacity.long -= removedLongSupport;
            nextCapacity.short -= removedShortSupport;
            OpenInterest memory nextOi = maker.liquidity == 0 ? nextOpenInterest(0, pos.delta.amount0()) : openInterest;
            checkUtilization(nextOi, nextCapacity);
            capacity.long -= removedLongSupport;
            capacity.short -= removedShortSupport;
        }

        if (pos.margin < 0) revert MarginTooLow();
        if (pos.margin < INT_MIN_OPENING_MARGIN && marginDelta < 0) revert MarginTooLow();
        marginTransfer(posId, marginDelta);

        if (maker.liquidity != 0) {
            uint256 fairPrice =
                PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
            int256 unrealizedPnl = makerUnrealizedPnl(pos, maker, fairPrice, snap.sqrtAmmPriceX96);
            uint256 posVal = positionValue(pos.delta, fairPrice, true);
            require(isHealthy(pos.margin, unrealizedPnl, posVal, pos.liqMarginRatio), MarginRatioTooLow());

            positions[posId] = pos;
            makerDetails[posId] = maker;
            refreshRates(snap.ammPriceX96, snap.indexX96);
            emit MakerAdjusted();
        } else {
            settleMaker(posId, pos, maker, snap, true);
            refreshRates(snap.ammPriceX96, snap.indexX96);
        }
    }

    function liquidateMaker(uint256 posId) external {
        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];
        require(maker.liquidity != 0, PositionDoesNotExist());

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;
        (Delta delta, Delta feeDelta) = modifyLiq(posId, maker.tickLower, maker.tickUpper, -maker.liquidity);

        int256 lpFees = feeDelta.amount1();
        (int256 feesAccrued,,) = makerFeesAccrued(pos, maker, snap.tick, newCumulatives);

        uint256 fairPrice = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
        uint256 posVal = positionValue(pos.delta, fairPrice, true);
        int256 liqFeeAmt = posVal.fullMulDiv(FEES.liqFee(), E6).toInt256();
        int256 unrealizedPnl = makerUnrealizedPnl(pos, maker, fairPrice, snap.sqrtAmmPriceX96);

        pos.margin += (lpFees - feesAccrued - liqFeeAmt).toInt128();
        lossState.totalMargin -= liqFeeAmt.toUint256().toUint128();
        pos.delta = pos.delta + delta - feeDelta;
        pos.lastCumlFundingX96 = newCumulatives.fundingX96;

        require(!isHealthy(pos.margin, unrealizedPnl, posVal, pos.liqMarginRatio), NotLiquidatable());
        Capacity memory nextCapacity = capacity;
        nextCapacity.long -= maker.longSupport;
        nextCapacity.short -= maker.shortSupport;
        checkUtilization(nextOpenInterest(0, pos.delta.amount0()), nextCapacity);
        capacity.long -= maker.longSupport;
        capacity.short -= maker.shortSupport;
        settleMaker(posId, pos, maker, snap, false);
        refreshRates(snap.ammPriceX96, snap.indexX96);

        SafeTransferLib.safeTransfer(USDC, msg.sender, liqFeeAmt.toUint256());
        emit MakerLiquidated();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* TAKER ACTIONS                                              */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function openTaker(address holder, uint128 margin, int256 perpDelta, uint256 amt1Limit)
        external
        returns (uint256 posId)
    {
        require(holder != address(0), InvalidHolder());
        require(margin >= MIN_OPENING_MARGIN, MarginTooLow());
        require(perpDelta != 0, ZeroDelta());
        checkUtilization(nextOpenInterest(0, perpDelta.toInt128()), capacity);

        posId = nextPosId++;
        _mint(holder, posId);

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;

        SwapResult memory sr = swap(perpDelta, snap);
        checkTakerAmountLimits(sr.delta, amt1Limit);

        updateOpenInterest(0, sr.delta.amount0());
        Rates memory _rates = refreshRates(sr.ammPriceX96, snap.indexX96);

        int128 marginAfterFees = (margin.toInt256() - sr.totalFeeAmt).toInt128();
        (uint24 initMr, uint24 liquidationMr, uint24 backstopMarginRatio) = MARGIN_RATIOS.takerMarginRatios();

        Position memory pos =
            Position(sr.delta, marginAfterFees, liquidationMr, backstopMarginRatio, cumulatives.fundingX96);
        TakerDetails memory taker =
            TakerDetails(cumulatives.longUtilFeePaymentsX96, cumulatives.shortUtilFeePaymentsX96);

        uint256 fairPrice = PRICING.fairPrice(sr.ammPriceX96, snap.indexX96, _rates.emaAmmPriceX96, _rates.emaIndexX96);
        int256 unrealizedPnl = takerUnrealizedPnl(pos, fairPrice);
        uint256 posVal = positionValue(sr.delta, fairPrice, false);
        require(isHealthy(marginAfterFees, unrealizedPnl, posVal, initMr), MarginRatioTooLow());

        positions[posId] = pos;
        takerDetails[posId] = taker;
        lossState.totalMargin += (margin - sr.externalFeeAmt).toUint128();

        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), margin);
        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);
        emit TakerOpened();
    }

    function adjustTaker(uint256 posId, int128 marginDelta, int256 perpDelta, uint256 amt1Limit) external {
        require(_isApprovedOrOwner(msg.sender, posId), UnauthorizedCaller());

        Position memory pos = positions[posId];
        TakerDetails memory taker = takerDetails[posId];
        require(makerDetails[posId].liquidity == 0, PositionDoesNotExist());
        int128 netPerpDelta = (int256(pos.delta.amount0()) + perpDelta).toInt128();

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;

        SwapResult memory sr = swap(perpDelta, snap);
        checkTakerAmountLimits(sr.delta, amt1Limit);

        Delta netDelta = pos.delta + sr.delta;
        checkUtilization(nextOpenInterest(pos.delta.amount0(), netPerpDelta), capacity);
        updateOpenInterest(pos.delta.amount0(), netDelta.amount0());
        Rates memory _rates = refreshRates(sr.ammPriceX96, snap.indexX96);

        (int256 accruedFees,,) = takerFeesAccrued(pos, taker, newCumulatives);
        pos.margin += (marginDelta - accruedFees - sr.totalFeeAmt).toInt128();
        lossState.totalMargin -= sr.externalFeeAmt.toUint128();

        pos.delta = netDelta;
        pos.lastCumlFundingX96 = cumulatives.fundingX96;
        taker = TakerDetails(cumulatives.longUtilFeePaymentsX96, cumulatives.shortUtilFeePaymentsX96);

        if (pos.margin < 0) revert MarginTooLow();
        if (pos.margin < INT_MIN_OPENING_MARGIN && marginDelta < 0) revert MarginTooLow();
        marginTransfer(posId, marginDelta);
        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);

        if (pos.delta.amount0() != 0) {
            uint256 fairPrice =
                PRICING.fairPrice(sr.ammPriceX96, snap.indexX96, _rates.emaAmmPriceX96, _rates.emaIndexX96);
            int256 unrealizedPnl = takerUnrealizedPnl(pos, fairPrice);
            uint256 posVal = positionValue(pos.delta, fairPrice, false);
            require(isHealthy(pos.margin, unrealizedPnl, posVal, pos.liqMarginRatio), MarginRatioTooLow());

            positions[posId] = pos;
            takerDetails[posId] = taker;
            emit TakerAdjusted();
        } else {
            closeTaker(posId, pos, true);
            emit TakerClosed();
        }
    }

    function liquidateTaker(uint256 posId) external {
        Position memory pos = positions[posId];
        TakerDetails memory taker = takerDetails[posId];
        require(pos.delta.amount0() != 0, PositionDoesNotExist());
        require(makerDetails[posId].liquidity == 0, PositionDoesNotExist());

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;
        SwapResult memory sr = swap(-pos.delta.amount0(), snap);

        updateOpenInterest(pos.delta.amount0(), 0);
        refreshRates(sr.ammPriceX96, snap.indexX96);

        (int256 accruedFees,,) = takerFeesAccrued(pos, taker, newCumulatives);
        uint256 fairPrice = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
        int256 unrealizedPnl = takerUnrealizedPnl(pos, fairPrice);
        uint256 posVal = positionValue(pos.delta, fairPrice, false);
        int256 liqFeeAmt = posVal.fullMulDiv(FEES.liqFee(), E6).toInt256();

        pos.margin += (-accruedFees - sr.totalFeeAmt - liqFeeAmt).toInt128();
        lossState.totalMargin -= (sr.externalFeeAmt + liqFeeAmt.toUint256()).toUint128();
        pos.delta = pos.delta + sr.delta;

        require(!isHealthy(pos.margin, unrealizedPnl, posVal, pos.liqMarginRatio), NotLiquidatable());
        closeTaker(posId, pos, false);

        SafeTransferLib.safeTransfer(USDC, address(PERP_FACTORY), sr.protocolFeeAmt);
        SafeTransferLib.safeTransfer(USDC, msg.sender, liqFeeAmt.toUint256());
        emit TakerLiquidated();
    }

    function backstopMaker(uint256 posId, address receiver, uint128 marginIn) external {
        Position memory pos = positions[posId];
        MakerDetails memory maker = makerDetails[posId];
        require(maker.liquidity != 0, PositionDoesNotExist());
        address oldOwner = ownerOf(posId);

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;

        int256 lpFees = 0;
        if (makerLpFeesAccrued(posId, maker) != 0) {
            (Delta delta, Delta feeDelta) = modifyLiq(posId, maker.tickLower, maker.tickUpper, 0);
            lpFees = feeDelta.amount1();
            pos.delta = pos.delta + delta - feeDelta;
        }
        (int256 feesAccrued,,) = makerFeesAccrued(pos, maker, snap.tick, newCumulatives);
        pos.margin += (lpFees - feesAccrued).toInt128();
        pos.lastCumlFundingX96 = newCumulatives.fundingX96;
        maker.lastCumlFunding = cumlFunding(maker.tickLower, maker.tickUpper, snap.tick, newCumulatives);
        maker.lastLongUtilFeeEarningsX96 = newCumulatives.longUtilFeeEarningsX96;
        maker.lastShortUtilFeeEarningsX96 = newCumulatives.shortUtilFeeEarningsX96;

        uint256 fairPrice = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
        int256 unrealizedPnl = makerUnrealizedPnl(pos, maker, fairPrice, snap.sqrtAmmPriceX96);
        uint256 posVal = positionValue(pos.delta, fairPrice, true);

        require(!isHealthy(pos.margin, unrealizedPnl, posVal, pos.backstopMarginRatio), NotLiquidatable());
        pos.margin += marginIn.toInt128();
        require(isHealthy(pos.margin, unrealizedPnl, posVal, pos.liqMarginRatio), MarginRatioTooLow());

        positions[posId] = pos;
        makerDetails[posId] = maker;
        refreshRates(snap.ammPriceX96, snap.indexX96);
        marginTransfer(posId, marginIn.toInt128());
        _transfer(oldOwner, receiver, posId);
        emit MakerBackstopped();
    }

    function backstopTaker(uint256 posId, address receiver, uint128 marginIn) external {
        Position memory pos = positions[posId];
        require(pos.delta.amount0() != 0, PositionDoesNotExist());
        require(makerDetails[posId].liquidity == 0, PositionDoesNotExist());
        address oldOwner = ownerOf(posId);
        TakerDetails memory taker = takerDetails[posId];

        (Snapshot memory snap, Cumulatives memory newCumulatives) = previewAccrual();
        cumulatives = newCumulatives;

        (int256 accruedFees,,) = takerFeesAccrued(pos, taker, newCumulatives);
        pos.margin += (-accruedFees).toInt128();
        pos.lastCumlFundingX96 = newCumulatives.fundingX96;
        taker = TakerDetails(cumulatives.longUtilFeePaymentsX96, cumulatives.shortUtilFeePaymentsX96);

        uint256 fairPrice = PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
        int256 unrealizedPnl = takerUnrealizedPnl(pos, fairPrice);
        uint256 posVal = positionValue(pos.delta, fairPrice, false);

        require(!isHealthy(pos.margin, unrealizedPnl, posVal, pos.backstopMarginRatio), NotLiquidatable());
        pos.margin += marginIn.toInt128();
        require(isHealthy(pos.margin, unrealizedPnl, posVal, pos.liqMarginRatio), MarginRatioTooLow());

        positions[posId] = pos;
        takerDetails[posId] = taker;
        refreshRates(snap.ammPriceX96, snap.indexX96);
        marginTransfer(posId, marginIn.toInt128());
        _transfer(oldOwner, receiver, posId);
        emit TakerBackstopped();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* RATE ACCRUAL                                               */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function refreshRates(uint256 newAmmPriceX96, uint256 newIndexX96) internal returns (Rates memory _rates) {
        _rates = rates;

        uint256 dt = block.timestamp - _rates.lastTouch;
        _rates.lastTouch = block.timestamp.toUint64();

        (_rates.emaAmmPriceX96, _rates.emaIndexX96) =
            emas(_rates.emaAmmPriceX96, _rates.emaIndexX96, newAmmPriceX96, newIndexX96, dt);
        _rates.fundingPerDay = FUNDING.funding(newAmmPriceX96, newIndexX96, _rates.emaAmmPriceX96, _rates.emaIndexX96);
        (_rates.longUtilFeePerDay, _rates.shortUtilFeePerDay) = FEES.utilFees(
            utilization(openInterest.long, capacity.long), utilization(openInterest.short, capacity.short)
        );

        rates = _rates;
    }

    function emas(
        uint256 lastEmaAmmPriceX96,
        uint256 lastEmaIndexX96,
        uint256 ammPriceObsX96,
        uint256 indexObsX96,
        uint256 dt
    ) public view returns (uint128 emaAmmPriceX96, uint128 emaIndexX96) {
        if (dt == 0) return (lastEmaAmmPriceX96.toUint128(), lastEmaIndexX96.toUint128());

        // alpha = e^(-dt/tau)
        uint256 alpha = (-dt.divWad(EMA_WINDOW).toInt256()).expWad().toUint256();

        // newEma = (lastEma * alpha) + (obs * [1 - alpha])
        emaAmmPriceX96 = ((lastEmaAmmPriceX96 * alpha + ammPriceObsX96 * (WAD - alpha)) / WAD).toUint128();
        emaIndexX96 = ((lastEmaIndexX96 * alpha + indexObsX96 * (WAD - alpha)) / WAD).toUint128();
    }

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* ACCOUNTING & RISK                                          */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    function checkMakerAmountLimits(int128 liquidityDelta, Delta delta, uint256 amt0Limit, uint256 amt1Limit)
        internal
        pure
    {
        if (liquidityDelta > 0) {
            require(delta.amount1().abs() <= amt1Limit && delta.amount0().abs() <= amt0Limit, MaxAmtExceeded());
        } else if (liquidityDelta < 0) {
            require(delta.amount1().abs() >= amt1Limit && delta.amount0().abs() >= amt0Limit, MinAmtUnmet());
        }
    }

    function checkTakerAmountLimits(Delta delta, uint256 amt1Limit) internal pure {
        if (delta.amount0() > 0) require(delta.amount1().abs() <= amt1Limit, MaxAmtExceeded());
        else if (delta.amount0() < 0) require(delta.amount1().abs() >= amt1Limit, MinAmtUnmet());
    }

    function modifyLiq(uint256 posId, int24 tickLower, int24 tickUpper, int128 liquidityDelta)
        internal
        returns (Delta delta, Delta feeDelta)
    {
        LiqParams memory params = LiqParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(MODIFY_LIQUIDITY, abi.encode(params)));
        (delta, feeDelta) = abi.decode(encodedDelta, (Delta, Delta));

        require(delta != BalanceDeltaLibrary.ZERO_DELTA, ZeroDelta());
    }

    function swap(int256 perpDelta, Snapshot memory snap) internal returns (SwapResult memory sr) {
        bool zeroForOne = perpDelta < 0;
        uint160 sqrtPriceLimitX96 = zeroForOne ? UNISWAP_MIN_SQRT_PRICE : UNISWAP_MAX_SQRT_PRICE;

        SwapParams memory params = SwapParams(zeroForOne, perpDelta, sqrtPriceLimitX96);
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(SWAP, abi.encode(params)));
        sr.delta = abi.decode(encodedDelta, (Delta));

        require(sr.delta.amount0() != 0 && sr.delta.amount1() != 0, ZeroDelta());
        require(sr.delta.amount0() == perpDelta, InsufficientLiquidityToFill());

        int24 tick;
        uint160 sqrtAmmPriceX96;
        (tick, sqrtAmmPriceX96, sr.ammPriceX96) = state();

        crossTicks(snap.tick, tick, zeroForOne);

        (uint256 sqrtMin, uint256 sqrtMax) =
            PRICE_IMPACT.sqrtPriceBounds(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
        require(sqrtAmmPriceX96 >= sqrtMin && sqrtAmmPriceX96 <= sqrtMax, PriceImpactTooHigh());

        uint256 volume = sr.delta.amount1().abs();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees();
        uint256 creatorFeeAmt = volume.fullMulDiv(creatorFee, E6);
        uint256 insuranceFeeAmt = volume.fullMulDiv(insuranceFee, E6);
        uint256 lpFeeAmt = volume.fullMulDiv(lpFee, E6);

        FeeFund memory _feeFund = feeFund;
        _feeFund.uncollectedFees += creatorFeeAmt.toUint128();
        feeFund = _feeFund;
        creditInsurance(insuranceFeeAmt);

        POOL_MANAGER.unlock(abi.encode(DONATE, abi.encode(lpFeeAmt)));

        sr.protocolFeeAmt = volume.fullMulDiv(PERP_FACTORY.protocolFee(), E6);
        sr.externalFeeAmt = creatorFeeAmt + insuranceFeeAmt + sr.protocolFeeAmt;
        sr.totalFeeAmt = (creatorFeeAmt + lpFeeAmt + insuranceFeeAmt + sr.protocolFeeAmt).toInt256();
    }

    function isHealthy(int256 margin, int256 unrealizedPnl, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        require(posVal != 0, PositionValueTooLow());
        int256 equity = margin + unrealizedPnl;
        uint256 marginRatio = equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal);
        return marginRatio >= refMr;
    }

    function marginTransfer(uint256 posId, int128 marginDelta) internal {
        if (marginDelta > 0) {
            lossState.totalMargin += marginDelta.abs().toUint128();
            SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), marginDelta.abs());
        } else if (marginDelta < 0) {
            transferToOwner(ownerOf(posId), marginDelta.abs());
        }
    }

    function makerSupports(uint160 sqrtAmmPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        pure
        returns (uint128 longSupport, uint128 shortSupport)
    {
        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        if (sqrtAmmPriceX96 <= sqrtPriceLowerX96) {
            longSupport =
                LiquidityAmounts.getAmount0ForLiquidity(sqrtPriceLowerX96, sqrtPriceUpperX96, liquidity).toUint128();
            shortSupport = 0;
        } else if (sqrtAmmPriceX96 >= sqrtPriceUpperX96) {
            longSupport = 0;
            shortSupport =
                LiquidityAmounts.getAmount0ForLiquidity(sqrtPriceLowerX96, sqrtPriceUpperX96, liquidity).toUint128();
        } else {
            longSupport =
                LiquidityAmounts.getAmount0ForLiquidity(sqrtAmmPriceX96, sqrtPriceUpperX96, liquidity).toUint128();
            shortSupport =
                LiquidityAmounts.getAmount0ForLiquidity(sqrtPriceLowerX96, sqrtAmmPriceX96, liquidity).toUint128();
        }
    }

    function removeMakerSupport(MakerDetails memory maker, uint128 oldLiquidity, uint128 newLiquidity)
        internal
        pure
        returns (
            uint128 removedLongSupport,
            uint128 removedShortSupport,
            uint128 remainingLongSupport,
            uint128 remainingShortSupport
        )
    {
        if (newLiquidity == 0) return (maker.longSupport, maker.shortSupport, 0, 0);

        remainingLongSupport = maker.longSupport.fullMulDiv(newLiquidity, oldLiquidity).toUint128();
        remainingShortSupport = maker.shortSupport.fullMulDiv(newLiquidity, oldLiquidity).toUint128();
        removedLongSupport = maker.longSupport - remainingLongSupport;
        removedShortSupport = maker.shortSupport - remainingShortSupport;
    }

    function makerLpFeesAccrued(uint256 posId, MakerDetails memory maker) internal view returns (int256 lpFees) {
        (, uint256 feeGrowthInside1X128) =
            StateLibrary.getFeeGrowthInside(POOL_MANAGER, POOL_ID, maker.tickLower, maker.tickUpper);
        (,, uint256 feeGrowthInside1LastX128) = StateLibrary.getPositionInfo(
            POOL_MANAGER, POOL_ID, address(this), maker.tickLower, maker.tickUpper, bytes32(posId)
        );
        lpFees =
            (feeGrowthInside1X128 - feeGrowthInside1LastX128).fullMulDiv(maker.liquidity.toUint256(), Q128).toInt256();
    }

    function utilization(uint128 oi, uint128 capacityAmount) internal pure returns (uint24 util) {
        if (oi == 0) return 0;
        if (capacityAmount == 0) return type(uint24).max;
        util = oi.fullMulDiv(E6, capacityAmount).toUint24();
    }

    function nextOpenInterest(int128 oldPerpDelta, int128 newPerpDelta) internal view returns (OpenInterest memory oi) {
        oi = openInterest;

        if (oldPerpDelta > 0) oi.long -= oldPerpDelta.abs().toUint128();
        else if (oldPerpDelta < 0) oi.short -= oldPerpDelta.abs().toUint128();

        if (newPerpDelta > 0) oi.long += newPerpDelta.abs().toUint128();
        else if (newPerpDelta < 0) oi.short += newPerpDelta.abs().toUint128();
    }

    function checkUtilization(OpenInterest memory oi, Capacity memory cap) internal pure {
        if (oi.long > cap.long) revert LongUtilizationExceeded();
        if (oi.short > cap.short) revert ShortUtilizationExceeded();
    }

    function updateOpenInterest(int128 oldPerpDelta, int128 newPerpDelta) internal {
        openInterest = nextOpenInterest(oldPerpDelta, newPerpDelta);
    }

    function creditInsurance(uint256 amount) internal {
        if (amount == 0) return;

        uint256 debt = lossState.badDebt;
        if (debt == 0) {
            feeFund.insurance += amount.toUint128();
            return;
        }

        uint256 debtPayment = amount > debt ? debt : amount;
        lossState.badDebt = (debt - debtPayment).toUint128();

        uint256 remainder = amount - debtPayment;
        if (remainder != 0) feeFund.insurance += remainder.toUint128();
    }

    function socializeBadDebt(uint256 badDebt) internal {
        uint256 insurance = feeFund.insurance;
        if (badDebt <= insurance) {
            feeFund.insurance -= badDebt.toUint128();
            return;
        }

        feeFund.insurance = 0;
        lossState.badDebt += (badDebt - insurance).toUint128();
    }

    function transferToOwner(address owner, uint256 amount) internal {
        if (amount == 0) return;
        uint256 funds = lossState.totalMargin;
        lossState.totalMargin = (funds - amount).toUint128();

        uint256 debt = lossState.badDebt;
        if (debt == 0) {
            SafeTransferLib.safeTransfer(USDC, owner, amount);
            return;
        }

        require(funds != 0, NoSystemFunds());

        uint256 fee = debt >= funds ? amount : amount.fullMulDivUp(debt, funds);
        if (fee > debt) fee = debt;

        lossState.badDebt = (debt - fee).toUint128();
        SafeTransferLib.safeTransfer(USDC, owner, amount - fee);
    }

    function settleMaker(
        uint256 posId,
        Position memory pos,
        MakerDetails memory maker,
        Snapshot memory snap,
        bool checkHealth
    ) internal {
        if (!isTickInitialized(maker.tickLower)) delete ticks[maker.tickLower];
        if (!isTickInitialized(maker.tickUpper)) delete ticks[maker.tickUpper];

        if (pos.delta.amount0() != 0) {
            (, pos.liqMarginRatio, pos.backstopMarginRatio) = MARGIN_RATIOS.takerMarginRatios();

            if (checkHealth) {
                uint256 fairPrice =
                    PRICING.fairPrice(snap.ammPriceX96, snap.indexX96, snap.emaAmmPriceX96, snap.emaIndexX96);
                int256 unrealizedPnl = takerUnrealizedPnl(pos, fairPrice);
                uint256 posVal = positionValue(pos.delta, fairPrice, false);
                require(isHealthy(pos.margin, unrealizedPnl, posVal, pos.liqMarginRatio), MarginRatioTooLow());
            } else {
                if (pos.margin < 0) {
                    socializeBadDebt(pos.margin.abs());
                    pos.margin = 0;
                }
            }

            positions[posId] = pos;
            takerDetails[posId] = TakerDetails(cumulatives.longUtilFeePaymentsX96, cumulatives.shortUtilFeePaymentsX96);
            updateOpenInterest(0, pos.delta.amount0());
            emit MakerConvertedToTaker();
        } else {
            int256 equity = pos.margin + pos.delta.amount1();

            if (checkHealth) {
                require(equity >= 0, NegativePositionEquity());
            } else {
                if (equity < 0) {
                    socializeBadDebt(equity.abs());
                    equity = 0;
                }
            }

            transferToOwner(ownerOf(posId), equity.toUint256());
            _burn(posId);
            delete positions[posId];
            emit MakerClosed();
        }
        delete makerDetails[posId];
    }

    function closeTaker(uint256 posId, Position memory pos, bool checkHealth) internal {
        int256 equity = pos.margin + pos.delta.amount1();

        if (checkHealth) {
            require(equity >= 0, NegativePositionEquity());
        } else {
            if (equity < 0) {
                socializeBadDebt(equity.abs());
                equity = 0;
            }
        }

        transferToOwner(ownerOf(posId), equity.toUint256());
        _burn(posId);
        delete positions[posId];
        delete takerDetails[posId];
    }

    function positionValue(Delta delta, uint256 fairPriceX96, bool isMaker) internal pure returns (uint256 value) {
        value = delta.amount0().abs().fullMulDivN(fairPriceX96, Q96_RES);
        if (isMaker) value += delta.amount1().abs();
    }

    function makerUnrealizedPnl(
        Position memory pos,
        MakerDetails memory maker,
        uint256 fairPriceX96,
        uint160 sqrtAmmPriceX96
    ) public pure returns (int256) {
        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(maker.tickUpper);
        (uint256 perps, uint256 usd) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtAmmPriceX96, sqrtPriceLowerX96, sqrtPriceUpperX96, maker.liquidity.abs().toUint128()
        );
        uint256 liquidityValue = positionValue(toBalanceDelta(perps.toInt128(), usd.toInt128()), fairPriceX96, true);

        uint256 posVal = positionValue(pos.delta, fairPriceX96, true);
        return liquidityValue.toInt256() - posVal.toInt256();
    }

    function takerUnrealizedPnl(Position memory pos, uint256 fairPriceX96) internal pure returns (int256) {
        return sFullMulDiv(pos.delta.amount0(), fairPriceX96.toInt256(), Q96, false) + pos.delta.amount1();
    }

    /// @notice Calculates the funding payment of an open maker or taker position.
    /// @dev This should be called after cumulative funding is updated to account for the time passed since the last update. If
    /// `payment` is positive, then that amount is paid by the holder. If negative, that amount is sent to the holder.
    // The base funding payment is position size multiplied by funding accrued per perp since entry. Perp delta is
    // negative for shorts, so payment signage is corrected. Maker perp delta is always <= 0 since perps are sent in.
    // For makers, funding uses the amount of perps sent and received over time as position size.
    // i.e. funding for a maker's remaining inventory over time minus funding for starting inventory (payment is <= 0)
    function makerFeesAccrued(
        Position memory pos,
        MakerDetails memory maker,
        int24 tick,
        Cumulatives memory newCumulatives
    ) internal view returns (int256 total, int256 funding, int256 utilRewards) {
        int256 baseFunding = sFullMulDiv(
            pos.delta.amount0(), newCumulatives.fundingX96 - pos.lastCumlFundingX96, Q96, true
        );

        uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory _cumlFunding = cumlFunding(maker.tickLower, maker.tickUpper, tick, newCumulatives);

        // Calculating funding below the maker's range:
        // get the amount of perps held by the maker when price is below the maker's range. Recall that makers sell off
        // usd and buy perps for downward price moves, so they hold their max perp amount when price is below the range
        uint256 perpAmtBelow =
            LiquidityAmounts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, maker.liquidity.abs().toUint128());

        // calculate funding accrued per perp held while price was below the range since entry and multiply by the
        // number of perps held by this position when price is below range
        int256 deltaCumlFundingBelowX96 = _cumlFunding.belowX96 - maker.lastCumlFunding.belowX96;
        int256 fundingBelow = sFullMulDiv(perpAmtBelow.toInt256(), deltaCumlFundingBelowX96, Q96, true);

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
        int256 fundingDivSqrtUpperX96 = sFullMulDiv(deltaCumlFundingWithinX96, INT_Q96, sqrtUpperX96, false);

        // (1 / √mark — 1 / √upper)
        int256 rangeComponentX96 = fundingDivSqrtAmmPriceX96 - fundingDivSqrtUpperX96;

        // liquidity * (1 / √mark — 1 / √upper)
        int256 fundingWithin = sFullMulDiv(maker.liquidity, rangeComponentX96, Q96, true);

        funding = baseFunding + fundingBelow + fundingWithin;
        utilRewards = ((newCumulatives.longUtilFeeEarningsX96 - maker.lastLongUtilFeeEarningsX96)
                .fullMulDiv(maker.longSupport, Q96)
                + (newCumulatives.shortUtilFeeEarningsX96 - maker.lastShortUtilFeeEarningsX96)
                .fullMulDiv(maker.shortSupport, Q96))
        .toInt256();
        total = funding - utilRewards;
    }

    function takerFeesAccrued(Position memory pos, TakerDetails memory td, Cumulatives memory newCumulatives)
        internal
        pure
        returns (int256 total, int256 funding, uint256 utilizationFee)
    {
        funding = sFullMulDiv(pos.delta.amount0(), newCumulatives.fundingX96 - pos.lastCumlFundingX96, Q96, true);
        if (pos.delta.amount0() > 0) {
            utilizationFee = (newCumulatives.longUtilFeePaymentsX96 - td.lastLongUtilFeePaymentsX96)
            .fullMulDivUp(pos.delta.amount0().abs(), Q96);
        } else if (pos.delta.amount0() < 0) {
            utilizationFee = (newCumulatives.shortUtilFeePaymentsX96 - td.lastShortUtilFeePaymentsX96)
            .fullMulDivUp(pos.delta.amount0().abs(), Q96);
        }
        total = funding + utilizationFee.toInt256();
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

    function cumlFunding(int24 lowerTick, int24 upperTick, int24 currentTick, Cumulatives memory newCumulatives)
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
            makerFunding.belowX96 = newCumulatives.fundingX96 - tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = newCumulatives.fundingDivSqrtPX96 - tickLower.cumlFundingDivSqrtPOppX96;
        }

        if (currentTick >= upperTick) {
            // if current tick above upper tick, then stored values represent cumulative funding below it
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = tickUpper.cumlFundingDivSqrtPOppX96;
        } else {
            // otherwise, we derive cumulative funding on the same side of the upper tick by taking the current global
            // cumulative and subtracting updates that happened above it
            cumlFundingBelowUpperX96 = newCumulatives.fundingX96 - tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = newCumulatives.fundingDivSqrtPX96 - tickUpper.cumlFundingDivSqrtPOppX96;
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

    /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
    /* MATH                                                       */
    /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

    /// @notice Returns `floor(x * y / d)` where `x` and `y` are signed integers and `d` is an unsigned integer
    /// @dev This function uses FixedPointMathLib.fullMulDiv. This function reverts if `d` is zero.
    /// @param a The first signed integer
    /// @param b The second signed integer
    /// @param denominator The
    /// @param roundUp Whether to round up the result
    /// @return result The result of the multiplication and division
    function sFullMulDiv(int256 a, int256 b, uint256 denominator, bool roundUp) internal pure returns (int256 result) {
        // convert the signed integers to unsigned while keeping track of the resulting sign after multiplication
        (uint256 unsignedA, uint256 unsignedB) = (a.abs(), b.abs());
        bool negative = ((a < 0 && b > 0) || (a > 0 && b < 0)) ? true : false;

        // use fullMulDiv to calculate absolute value of result, then convert back to a signed integer and add signage
        uint256 unsignedResult = FixedPointMathLib.fullMulDiv(unsignedA, unsignedB, denominator);
        bool hasRemainder = mulmod(unsignedA, unsignedB, denominator) != 0;
        return (hasRemainder && roundUp ? 1 : 0).toInt256()
            + (negative ? -unsignedResult.toInt256() : unsignedResult.toInt256());
    }

    function previewTakerFeeAccrual() internal view returns (Cumulatives memory newCumulatives) {
        (, newCumulatives) = previewAccrual();
    }
}
