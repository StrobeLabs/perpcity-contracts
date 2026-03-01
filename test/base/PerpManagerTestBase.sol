// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../../src/PerpManager.sol";
import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import "../../src/libraries/Constants.sol";
import {UniV4Router as Router} from "../../src/libraries/UniV4Router.sol";
import {Fees} from "../../src/modules/upgradeable/Fees.sol";
import {Lockup} from "../../src/modules/upgradeable/Lockup.sol";
import {MarginRatios} from "../../src/modules/upgradeable/MarginRatios.sol";
import {SqrtPriceImpactLimit} from "../../src/modules/upgradeable/SqrtPriceImpactLimit.sol";
import {BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE} from "../utils/PoolManagerBytecode.sol";
import {TestnetUSDC} from "../utils/TestnetUSDC.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {BeaconRegistry} from "@strobe/beacons/src/BeaconRegistry.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Test} from "forge-std/Test.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

abstract contract PerpManagerTestBase is Test {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    struct CloseTestSnapshot {
        IPerpManager.Position position;
        uint128 longOI;
        uint128 shortOI;
        uint128 insurance;
        uint256 holderBalance;
        uint256 vaultBalance;
    }

    struct DeployBeaconInputs {
        uint256 initialBeaconIndexX96;
        uint16 initialBeaconCardinalityCap;
    }

    struct RegisterBeaconAndModulesInputs {
        address beacon;
        bool registerFees;
        bool registerMarginRatios;
        bool registerLockup;
        bool registerSqrtPriceImpactLimit;
    }

    struct CreatePerpInputs {
        address caller;
    }

    struct OpenMakerInputs {
        address caller;
        address holder;
        int24 tickLower;
        int24 tickUpper;
        uint24 marginRatio;
        uint128 margin;
        uint128 maxAmt0In;
        uint128 maxAmt1In;
    }

    struct OpenTakerInputs {
        address caller;
        address holder;
        bool isLong;
        uint24 marginRatio;
        uint256 notional;
        uint128 unspecifiedAmountLimit;
    }

    uint256 constant SQRT_99_PERCENT = 994987437106619955;
    uint256 constant SQRT_101_PERCENT = 1004987562112089027;

    IPoolManager public poolManager = IPoolManager(BASE_SEPOLIA_POOL_MANAGER);
    ERC20 public usdc = ERC20(USDC);

    BeaconRegistry public beaconRegistry;
    PerpManager public perpManager;

    Fees public fees;
    MarginRatios public marginRatios;
    Lockup public lockup;
    SqrtPriceImpactLimit public sqrtPriceImpactLimit;

    address public owner = makeAddr("owner");

    /* SETUP */

    function setUp() public {
        // deploy pool manager
        vm.etch(BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE);

        // deploy usdc
        deployCodeTo("TestnetUSDC.sol", USDC);

        // deploy beacon registry
        beaconRegistry = new BeaconRegistry(owner);

        // deploy perp manager
        perpManager = new PerpManager(owner, beaconRegistry);

        // deploy modules using upgradeable proxy pattern
        Fees feesImpl = new Fees();
        address feesProxy = LibClone.deployERC1967(address(feesImpl));
        Fees(feesProxy).initialize(owner, address(perpManager));
        fees = Fees(feesProxy);

        MarginRatios marginRatiosImpl = new MarginRatios();
        address marginRatiosProxy = LibClone.deployERC1967(address(marginRatiosImpl));
        MarginRatios(marginRatiosProxy).initialize(owner);
        marginRatios = MarginRatios(marginRatiosProxy);

        Lockup lockupImpl = new Lockup();
        address lockupProxy = LibClone.deployERC1967(address(lockupImpl));
        Lockup(lockupProxy).initialize(owner);
        lockup = Lockup(lockupProxy);

        SqrtPriceImpactLimit sqrtPriceImpactLimitImpl = new SqrtPriceImpactLimit();
        address sqrtPriceImpactLimitProxy = LibClone.deployERC1967(address(sqrtPriceImpactLimitImpl));
        SqrtPriceImpactLimit(sqrtPriceImpactLimitProxy).initialize(owner);
        sqrtPriceImpactLimit = SqrtPriceImpactLimit(sqrtPriceImpactLimitProxy);
    }

    /* UTILITY */

    function deployBeacon(DeployBeaconInputs memory inputs) internal returns (address beacon) {
        ECDSAVerifier verifier = new ECDSAVerifier(owner);
        uint256 minBeaconIndexX96 = MIN_SQRT_PRICE_X96.fullMulDivUp(MIN_SQRT_PRICE_X96, UINT_Q96);
        uint256 maxBeaconIndexX96 = MAX_SQRT_PRICE_X96.fullMulDiv(MAX_SQRT_PRICE_X96, UINT_Q96);
        inputs.initialBeaconIndexX96 = bound(inputs.initialBeaconIndexX96, minBeaconIndexX96, maxBeaconIndexX96);

        return address(new IdentityBeacon(verifier, inputs.initialBeaconIndexX96));
    }

    /// @dev if beacon is address(0), it will not be registered
    function registerBeaconAndModules(RegisterBeaconAndModulesInputs memory inputs) internal {
        vm.startPrank(owner);

        if (inputs.beacon != address(0)) beaconRegistry.registerBeacon(IBeacon(inputs.beacon));
        if (inputs.registerFees) perpManager.registerModule(IPerpManager.Module.Fees, address(fees));
        if (inputs.registerMarginRatios) {
            perpManager.registerModule(IPerpManager.Module.MarginRatios, address(marginRatios));
        }
        if (inputs.registerLockup) perpManager.registerModule(IPerpManager.Module.LockupPeriod, address(lockup));
        if (inputs.registerSqrtPriceImpactLimit) {
            perpManager.registerModule(IPerpManager.Module.SqrtPriceImpactLimit, address(sqrtPriceImpactLimit));
        }

        vm.stopPrank();
    }

    function registerBeaconAndModules(address beacon) internal {
        vm.startPrank(owner);

        beaconRegistry.registerBeacon(IBeacon(beacon));
        perpManager.registerModule(IPerpManager.Module.Fees, address(fees));
        perpManager.registerModule(IPerpManager.Module.MarginRatios, address(marginRatios));
        perpManager.registerModule(IPerpManager.Module.LockupPeriod, address(lockup));
        perpManager.registerModule(IPerpManager.Module.SqrtPriceImpactLimit, address(sqrtPriceImpactLimit));

        vm.stopPrank();
    }

    function genCreatePerpParams(CreatePerpInputs memory inputs, address beacon)
        internal
        returns (IPerpManager.CreatePerpParams memory params)
    {
        vm.assume(inputs.caller != address(0));

        params = IPerpManager.CreatePerpParams({
            beacon: beacon,
            fees: fees,
            marginRatios: marginRatios,
            lockupPeriod: lockup,
            sqrtPriceImpactLimit: sqrtPriceImpactLimit
        });
    }

    function createPerp(CreatePerpInputs memory inputs, address beacon) internal returns (PoolId perpId) {
        IPerpManager.CreatePerpParams memory params = genCreatePerpParams(inputs, beacon);
        vm.prank(inputs.caller);
        perpId = perpManager.createPerp(params);
    }

    function genOpenMakerParams(PoolId perpId, OpenMakerInputs memory inputs)
        internal
        returns (IPerpManager.OpenMakerPositionParams memory params)
    {
        vm.assume(inputs.caller != address(0));
        vm.assume(inputs.holder != address(0));
        // Exclude system contract addresses that could cause unexpected behavior
        vm.assume(inputs.caller != USDC);
        vm.assume(inputs.holder != USDC);
        vm.assume(inputs.caller != address(POOL_MANAGER));
        vm.assume(inputs.holder != address(POOL_MANAGER));
        vm.assume(inputs.caller != address(perpManager));
        vm.assume(inputs.holder != address(perpManager));

        int24 maxLowerTick = MAX_TICK - TICK_SPACING;
        inputs.tickLower = bound(inputs.tickLower, MIN_TICK, maxLowerTick).toInt24();
        inputs.tickLower = (inputs.tickLower / TICK_SPACING) * TICK_SPACING;

        int24 minUpperTick = inputs.tickLower + TICK_SPACING;
        inputs.tickUpper = bound(inputs.tickUpper, minUpperTick, MAX_TICK).toInt24();
        inputs.tickUpper = (inputs.tickUpper / TICK_SPACING) * TICK_SPACING;

        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), true);
        inputs.marginRatio = bound(inputs.marginRatio, mrs.min, mrs.max).toUint24();

        inputs.margin = bound(inputs.margin, MIN_OPENING_MARGIN, type(uint64).max).toUint128();

        uint256 targetLiquidityValue = inputs.margin.fullMulDiv(SCALE_1E6, inputs.marginRatio);
        require(targetLiquidityValue > 0, "targetLiquidityValue must be greater than 0");

        (uint128 liquidity, uint256 liquidityVal) =
            estimateLiquidityFromValue(perpId, inputs.tickLower, inputs.tickUpper, targetLiquidityValue);

        if (liquidityVal != targetLiquidityValue) {
            inputs.margin = liquidityVal.fullMulDivUp(inputs.marginRatio, SCALE_1E6).toUint128();
        }

        return IPerpManager.OpenMakerPositionParams({
            holder: inputs.holder,
            margin: inputs.margin,
            liquidity: liquidity.toUint120(),
            tickLower: inputs.tickLower,
            tickUpper: inputs.tickUpper,
            maxAmt0In: type(uint128).max,
            maxAmt1In: type(uint128).max
        });
    }

    function openMakerPositionAroundCurrentPrice(OpenMakerInputs memory inputs, PoolId perpId)
        internal
        returns (IPerpManager.Position memory makerPos)
    {
        (, int24 tick,,) = slot0(perpId);

        int256 maxTickLower = FixedPointMathLib.max(tick - TICK_SPACING, MIN_TICK);
        inputs.tickLower = bound(inputs.tickLower, MIN_TICK, maxTickLower).toInt24();
        inputs.tickLower = (inputs.tickLower / TICK_SPACING) * TICK_SPACING;

        int256 minTickUpper = FixedPointMathLib.min(tick + TICK_SPACING, MAX_TICK);
        inputs.tickUpper = bound(inputs.tickUpper, minTickUpper, MAX_TICK).toInt24();
        inputs.tickUpper = (inputs.tickUpper / TICK_SPACING) * TICK_SPACING;

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(perpId, inputs);
        mintAndApprove(inputs.caller, params.margin);

        vm.prank(inputs.caller);
        uint256 makerPosId = perpManager.openMakerPos(perpId, params);
        makerPos = pos(makerPosId);
    }

    /// @dev assumes one maker position open around the current price
    function genOpenTakerParams(PoolId perpId, OpenTakerInputs memory inputs, IPerpManager.Position memory makerPos)
        internal
        returns (IPerpManager.OpenTakerPositionParams memory params, uint256 totalFees)
    {
        vm.assume(inputs.caller != address(0));
        vm.assume(inputs.holder != address(0));
        // Exclude system contract addresses that could cause unexpected behavior
        vm.assume(inputs.caller != USDC);
        vm.assume(inputs.holder != USDC);
        vm.assume(inputs.caller != address(POOL_MANAGER));
        vm.assume(inputs.holder != address(POOL_MANAGER));
        vm.assume(inputs.caller != address(perpManager));
        vm.assume(inputs.holder != address(perpManager));

        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), false);
        inputs.marginRatio = bound(inputs.marginRatio, mrs.min, mrs.max).toUint24();

        uint256 minNotional = MIN_OPENING_MARGIN.fullMulDivUp(SCALE_1E6, inputs.marginRatio);
        uint256 maxNotional = maxTakerNotional(perpId, makerPos, inputs.isLong);
        vm.assume(minNotional <= maxNotional);
        inputs.notional = bound(inputs.notional, minNotional, maxNotional);

        uint128 margin = inputs.notional.fullMulDiv(inputs.marginRatio, SCALE_1E6).toUint128();

        uint256 notionalForFees = margin.fullMulDiv(SCALE_1E6, inputs.marginRatio);
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(config(perpId));
        uint24 protocolFee = perpManager.protocolFee();

        uint256 creatorFeeAmt = notionalForFees.mulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = notionalForFees.mulDiv(insuranceFee, SCALE_1E6);
        uint256 lpFeeAmt = notionalForFees.mulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = notionalForFees.mulDiv(protocolFee, SCALE_1E6);

        totalFees = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt;

        params = IPerpManager.OpenTakerPositionParams({
            holder: inputs.holder,
            isLong: inputs.isLong,
            margin: margin,
            marginRatio: inputs.marginRatio,
            unspecifiedAmountLimit: inputs.isLong ? 0 : type(uint128).max
        });
    }

    function genAdjustMarginParams(uint256 posId, int256 marginDelta)
        internal
        returns (IPerpManager.AdjustMarginParams memory params)
    {
        IPerpManager.Position memory pos = pos(posId);
        bool isMaker = pos.makerDetails.liquidity > 0;

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(pos.perpId), isMaker);

        uint256 minMargin = notional.fullMulDivUp(mrs.min, SCALE_1E6);
        minMargin = FixedPointMathLib.max(minMargin, MIN_OPENING_MARGIN);
        uint256 maxMargin = notional.fullMulDiv(mrs.max, SCALE_1E6);
        int256 minMarginDelta = minMargin.toInt256() - netMargin;
        int256 maxMarginDelta = maxMargin.toInt256() - netMargin;

        vm.assume(maxMarginDelta >= minMarginDelta);

        params.posId = posId;
        params.marginDelta = bound(marginDelta, minMarginDelta, maxMarginDelta);
        vm.assume(params.marginDelta != 0);
    }

    function genAdjustNotionalParams(
        uint256 posId,
        int256 usdDelta,
        IPerpManager.Position memory makerPos,
        bool deltaGroup
    ) internal returns (IPerpManager.AdjustNotionalParams memory params, uint256 totalFees) {
        IPerpManager.Position memory position = pos(posId);
        bool currentlyLong = position.entryPerpDelta > 0;

        (, int256 pnl,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        uint256 netMarginUint = netMargin.toUint256();
        int256 adjustedNotional = currentlyLong ? -notional.toInt256() : notional.toInt256();

        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(position.perpId), false);

        int256 minNotional = netMarginUint.fullMulDiv(SCALE_1E6, mrs.max).toInt256();
        int256 maxNotional = netMarginUint.fullMulDiv(SCALE_1E6, mrs.min).toInt256();

        int256 minUsdDelta;
        int256 maxUsdDelta;
        if (deltaGroup) {
            minNotional = -minNotional;
            maxNotional = -maxNotional;

            minUsdDelta = maxNotional - adjustedNotional;
            maxUsdDelta = minNotional - adjustedNotional;
        } else {
            minUsdDelta = minNotional - adjustedNotional;
            maxUsdDelta = maxNotional - adjustedNotional;
        }

        usdDelta = bound(usdDelta, minUsdDelta, maxUsdDelta);

        int256 maxDelta = maxTakerNotional(position.perpId, makerPos, false).toInt256();
        int256 minDelta = -maxTakerNotional(position.perpId, makerPos, true).toInt256();

        vm.assume(usdDelta >= minDelta && usdDelta <= maxDelta);
        vm.assume(usdDelta != 0);

        bool isBuy = usdDelta < 0;

        // First swap: the adjustment swap
        // Note: poolKey will be overwritten by quoteTwoSwaps, so we use an empty one
        PoolKey memory emptyPoolKey;
        Router.SwapConfig memory firstSwap = Router.SwapConfig({
            poolKey: emptyPoolKey,
            isExactIn: isBuy,
            zeroForOne: !isBuy,
            amountSpecified: usdDelta.abs(),
            sqrtPriceLimitX96: 0,
            unspecifiedAmountLimit: 0
        });

        // Calculate new perp delta after first swap (need to quote first swap alone to get perpDelta)
        (, int256 perpDelta1,) = perpManager.quoteSwap(position.perpId, !isBuy, isBuy, usdDelta.abs(), 0);

        int256 newPerpDelta = position.entryPerpDelta + perpDelta1;
        bool newIsLong = newPerpDelta > 0;

        // Second swap: closing the new position
        Router.SwapConfig memory secondSwap = Router.SwapConfig({
            poolKey: emptyPoolKey,
            isExactIn: newIsLong,
            zeroForOne: newIsLong,
            amountSpecified: newPerpDelta.abs(),
            sqrtPriceLimitX96: 0,
            unspecifiedAmountLimit: 0
        });

        // Quote both swaps together to get accurate notional at post-adjustment price
        (,, int256 actualUsdDelta1,, int256 actualUsdDelta2) =
            perpManager.quoteTwoSwaps(position.perpId, firstSwap, secondSwap);

        uint256 usdDeltaAbs = actualUsdDelta1.abs();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(config(position.perpId));
        uint24 protocolFee = perpManager.protocolFee();

        uint256 creatorFeeAmt = usdDeltaAbs.mulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = usdDeltaAbs.mulDiv(insuranceFee, SCALE_1E6);
        uint256 lpFeeAmt = usdDeltaAbs.mulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = usdDeltaAbs.mulDiv(protocolFee, SCALE_1E6);

        totalFees = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt;

        // newMargin = netMargin - pnl - totalFees (pnl is already included in netMargin, so subtract it)
        uint256 newMargin = (netMargin - pnl).toUint256() - totalFees;
        // newNotional is the USD value when closing the new position (from second swap)
        uint256 newNotional = actualUsdDelta2.abs();
        uint256 newMarginRatio = newMargin.fullMulDiv(SCALE_1E6, newNotional);

        vm.assume(newMarginRatio >= mrs.min && newMarginRatio <= mrs.max);

        (uint160 sqrtPriceX96,,,) = slot0(position.perpId);
        uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);
        vm.assume(usdDeltaAbs.fullMulDiv(UINT_Q96, priceX96) > 0);

        params = IPerpManager.AdjustNotionalParams({
            posId: posId, usdDelta: usdDelta, perpLimit: usdDelta > 0 ? type(uint128).max : 0
        });
    }

    function genCloseTakerPositionParams(uint256 posId)
        internal
        returns (IPerpManager.ClosePositionParams memory params)
    {
        params = IPerpManager.ClosePositionParams({
            posId: posId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max
        });
    }

    function genCloseMakerPositionParams(uint256 posId)
        internal
        pure
        returns (IPerpManager.ClosePositionParams memory params)
    {
        params = IPerpManager.ClosePositionParams({
            posId: posId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max
        });
    }

    function maxTakerNotional(PoolId perpId, IPerpManager.Position memory makerPos, bool isLong)
        internal
        returns (uint256 maxNotional)
    {
        (uint160 sqrtPriceX96, uint160 sqrtPriceLimitX96) = getSqrtPriceBounds(perpId, makerPos, isLong);
        uint256 sqrtPriceDiffX96 = (sqrtPriceLimitX96.toInt256() - sqrtPriceX96.toInt256()).abs();

        // delta1 = L * (sqrtP_end - sqrtP_start) / Q96
        return makerPos.makerDetails.liquidity.fullMulDiv(sqrtPriceDiffX96, UINT_Q96);
    }

    function getSqrtPriceBounds(PoolId perpId, IPerpManager.Position memory makerPos, bool isLong)
        internal
        returns (uint160 sqrtPriceX96, uint160 closestSqrtPriceLimitX96)
    {
        int24 liquidityTickBoundary = isLong ? makerPos.makerDetails.tickUpper : makerPos.makerDetails.tickLower;
        uint160 liquiditySqrtPriceLimitX96 = TickMath.getSqrtPriceAtTick(liquidityTickBoundary);
        uint160 priceImpactSqrtPriceLimit = sqrtPriceLimitX96(perpId, !isLong);

        if (isLong) {
            closestSqrtPriceLimitX96 = liquiditySqrtPriceLimitX96 < priceImpactSqrtPriceLimit
                ? liquiditySqrtPriceLimitX96
                : priceImpactSqrtPriceLimit;
        } else {
            closestSqrtPriceLimitX96 = liquiditySqrtPriceLimitX96 > priceImpactSqrtPriceLimit
                ? liquiditySqrtPriceLimitX96
                : priceImpactSqrtPriceLimit;
        }

        (sqrtPriceX96,,,) = slot0(perpId);
    }

    function mintAndApprove(address caller, uint256 amount) internal {
        deal(USDC, caller, amount);
        vm.prank(caller);
        usdc.approve(address(perpManager), amount);
    }

    function captureCloseSnapshot(uint256 posId, PoolId perpId, address holder, address vault)
        internal
        view
        returns (CloseTestSnapshot memory snapshot)
    {
        snapshot.position = pos(posId);
        (snapshot.longOI, snapshot.shortOI) = perpManager.takerOpenInterest(perpId);
        snapshot.insurance = perpManager.insurance(perpId);
        snapshot.holderBalance = usdc.balanceOf(holder);
        snapshot.vaultBalance = usdc.balanceOf(vault);
    }

    function openMakerPosition(OpenMakerInputs memory inputs, PoolId perpId)
        internal
        returns (IPerpManager.Position memory makerPos, uint256 makerPosId)
    {
        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(perpId, inputs);
        mintAndApprove(inputs.caller, params.margin);

        vm.prank(inputs.caller);
        makerPosId = perpManager.openMakerPos(perpId, params);
        makerPos = pos(makerPosId);
    }

    function openTakerPosition(OpenTakerInputs memory inputs, PoolId perpId, IPerpManager.Position memory makerPos)
        internal
        returns (IPerpManager.Position memory takerPos, uint256 takerPosId)
    {
        (IPerpManager.OpenTakerPositionParams memory params, uint256 totalFees) =
            genOpenTakerParams(perpId, inputs, makerPos);
        mintAndApprove(inputs.caller, params.margin + totalFees);

        vm.prank(inputs.caller);
        takerPosId = perpManager.openTakerPos(perpId, params);
        takerPos = pos(takerPosId);
    }

    /// @dev via ir sometimes caches the block.timestamp call this.time() to get an up to date value
    function time() external view returns (uint256) {
        return block.timestamp;
    }

    function slot0(PoolId perpId)
        internal
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)
    {
        (sqrtPriceX96, tick, protocolFee, lpFee) = StateLibrary.getSlot0(poolManager, perpId);
    }

    /// @dev Helper for try-catch on quoteClosePosition (uses low-level call to catch reverts)
    function tryQuoteClose(uint256 posId) external returns (bool success, int256 netMargin) {
        // Use low-level call to catch all reverts including panics
        bytes memory callData = abi.encodeWithSelector(perpManager.quoteClosePosition.selector, posId);
        (bool ok, bytes memory data) = address(perpManager).call(callData);

        if (!ok || data.length == 0) return (false, 0);
        bytes memory unexpectedReason;
        (unexpectedReason,,, netMargin,,) = abi.decode(data, (bytes, int256, int256, int256, bool, uint256));
        // If unexpectedReason is non-empty, the close would have failed
        if (unexpectedReason.length > 0) return (false, 0);
        return (true, netMargin);
    }

    function config(PoolId perpId) internal view returns (IPerpManager.PerpConfig memory cfg) {
        (cfg.key, cfg.creator, cfg.vault, cfg.beacon,,,,) = perpManager.cfgs(perpId);

        cfg.fees = fees;
        cfg.marginRatios = marginRatios;
        cfg.lockupPeriod = lockup;
        cfg.sqrtPriceImpactLimit = sqrtPriceImpactLimit;
    }

    function pos(uint256 posId) internal view returns (IPerpManager.Position memory position) {
        (
            position.perpId,
            position.margin,
            position.entryPerpDelta,
            position.entryUsdDelta,
            position.entryCumlFundingX96,
            position.entryCumlBadDebtX96,
            position.entryCumlUtilizationX96,
            position.marginRatios,
            position.makerDetails
        ) = perpManager.positions(posId);
    }

    /// @dev binary search for the smallest liquidity amount that satisfies the target liquidity value
    /// @dev assumes max liquidity is type(uint120).max
    function estimateLiquidityFromValue(PoolId perpId, int24 tickLower, int24 tickUpper, uint256 targetLiquidityValue)
        internal
        view
        returns (uint128 liquidity, uint256 liquidityVal)
    {
        require(tickLower < tickUpper, "tickLower must be less than tickUpper");
        require(targetLiquidityValue > 0, "targetLiquidityValue must be greater than 0");

        (uint160 sqrtPriceX96,,,) = slot0(perpId);
        uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);

        uint128 min = 0;
        uint128 max = type(uint120).max;

        for (uint256 i = 0; i < 120; i++) {
            if (max - min <= 1) break;

            uint128 mid = (min + max) / 2;
            uint256 midLiquidityValue = liquidityValue(perpId, priceX96, tickLower, tickUpper, mid);

            if (midLiquidityValue >= targetLiquidityValue) max = mid;
            else min = mid;
        }

        liquidity = max;
        liquidityVal = liquidityValue(perpId, priceX96, tickLower, tickUpper, liquidity);
    }

    function liquidityValue(PoolId perpId, uint256 priceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        view
        returns (uint256 liquidityValue)
    {
        (uint256 amt0, uint256 amt1) = getBalanceDelta(perpId, tickLower, tickUpper, liquidity);
        return amt0.fullMulDiv(priceX96, UINT_Q96) + amt1;
    }

    /// @dev copied from Uniswap
    function getBalanceDelta(PoolId perpId, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        view
        returns (uint256 amount0, uint256 amount1)
    {
        (uint160 sqrtPriceX96, int24 tick,,) = slot0(perpId);
        BalanceDelta delta;
        int128 liquidityDelta = int128(liquidity);

        if (tick < tickLower) {
            // current tick is below the passed range; liquidity can only become in range by crossing from left to
            // right, when we'll need _more_ currency0 (it's becoming more valuable) so user must provide it
            delta = toBalanceDelta(
                int128(
                    SqrtPriceMath.getAmount0Delta(
                        TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta
                    )
                ),
                0
            );
        } else if (tick < tickUpper) {
            delta = toBalanceDelta(
                int128(
                    SqrtPriceMath.getAmount0Delta(sqrtPriceX96, TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta)
                ),
                int128(
                    SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(tickLower), sqrtPriceX96, liquidityDelta)
                )
            );
        } else {
            // current tick is above the passed range; liquidity can only become in range by crossing from right to
            // left, when we'll need _more_ currency1 (it's becoming more valuable) so user must provide it
            delta = toBalanceDelta(
                0,
                int128(
                    SqrtPriceMath.getAmount1Delta(
                        TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta
                    )
                )
            );
        }

        amount0 = delta.amount0() > 0 ? uint128(delta.amount0()) : uint128(-delta.amount0());
        amount1 = delta.amount1() > 0 ? uint128(delta.amount1()) : uint128(-delta.amount1());
    }

    /// @dev copied from PerpLogic.sol
    function sqrtPriceLimitX96(PoolId perpId, bool zeroForOne) internal returns (uint160 limit) {
        IPerpManager.PerpConfig memory perpConfig = config(perpId);

        uint256 twAvgSqrtPX96 = perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
        uint256 multiplierX96 = perpConfig.sqrtPriceImpactLimit.sqrtPriceImpactLimit(perpConfig, zeroForOne);

        uint256 limit256 = twAvgSqrtPX96.fullMulDiv(multiplierX96, UINT_Q96);

        if (limit256 > MAX_SQRT_PRICE_X96) limit256 = MAX_SQRT_PRICE_X96 - 1;
        if (limit256 < MIN_SQRT_PRICE_X96) limit256 = MIN_SQRT_PRICE_X96 + 1;

        return limit256.toUint160();
    }
}
