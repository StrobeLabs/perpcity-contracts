// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TestnetUSDC} from "../utils/TestnetUSDC.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

/// @dev Contract account that owns a ladder of maker positions and executes a whole rebalance in one
/// transaction — the batched counterpart of the mirror maker's one-tx-per-band march.
contract MarchBatcher {
    using SafeTransferLib for address;

    Perp internal immutable PERP;

    constructor(Perp perp) {
        PERP = perp;
        USDC.safeApprove(address(perp), type(uint256).max);
    }

    function openLadder(OpenMakerParams[] calldata params) external returns (uint256[] memory ids) {
        ids = new uint256[](params.length);
        for (uint256 i; i < params.length; ++i) {
            ids[i] = PERP.openMaker(params[i]);
        }
    }

    function march(AdjustMakerParams[] calldata params) external {
        for (uint256 i; i < params.length; ++i) {
            PERP.adjustMaker(params[i]);
        }
    }
}

/// @dev Gas benchmark suite. Print-only (no assertions on gas numbers) so it can never break CI.
/// Run with:  forge test --match-contract GasProfileTest --isolate -vv
/// --isolate executes every top-level call as its own transaction, so storage/account access costs
/// are realistically cold, per-tx refund caps apply, and numbers approximate on-chain execution gas
/// (add ~21k intrinsic + calldata to each figure for full tx gas).
contract GasProfileTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    Perp internal perp;
    uint256 internal maker1Id;
    uint256 internal maker2Id;
    uint256 internal fundedNonce;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        // Baseline liquidity: maker1 tight around price, maker2 wide.
        maker1Id = _openFundedMakerP(maker1Params);
        maker2Id = _openFundedMakerP(maker2Params);
        // Let the market breathe once so cumulatives/rates are non-trivial.
        skip(1 hours);
        perp.touch();
    }

    /*//////////////////////////////////////////////////////////////////////
                                   HELPERS
    //////////////////////////////////////////////////////////////////////*/

    function _g(string memory label) internal view {
        VmSafe.Gas memory g = vm.lastCallGas();
        console2.log(string.concat("GAS|", label, "|"), uint256(g.gasTotalUsed), uint256(uint64(g.gasRefunded)));
    }

    function _fundedAddr() internal returns (address a) {
        a = address(uint160(0xFEED0000 + ++fundedNonce));
    }

    function _openFundedMakerP(OpenMakerParams memory p) internal returns (uint256 posId) {
        address opener = _fundedAddr();
        deal(USDC, opener, p.margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), p.margin);
        posId = perp.openMaker(p);
        vm.stopPrank();
    }

    function _openFundedMaker(int24 tickLower, int24 tickUpper, uint128 liquidity, uint128 margin)
        internal
        returns (uint256 posId)
    {
        address holder = _fundedAddr();
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams(holder, margin, tickLower, tickUpper, liquidity, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
        vm.stopPrank();
    }

    function _openFundedTaker(uint128 margin, int256 perpDelta) internal returns (uint256 posId, address holder) {
        holder = _fundedAddr();
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams(
                holder, margin, perpDelta, perpDelta > 0 ? type(uint256).max : 0, type(uint256).max, EXPIRE_AFTER
            )
        );
        vm.stopPrank();
    }

    function _approvedTaker(uint128 margin) internal returns (address holder) {
        holder = _fundedAddr();
        deal(USDC, holder, margin);
        vm.prank(holder);
        USDC.safeApprove(address(perp), margin);
    }

    /*//////////////////////////////////////////////////////////////////////
                              KEEPER / ACCRUAL
    //////////////////////////////////////////////////////////////////////*/

    function test_gas_touch() public {
        skip(1 hours);
        perp.touch();
        _g("touch_idle1h");

        perp.touch();
        _g("touch_sameBlock");

        skip(1 days);
        perp.touch();
        _g("touch_idle1d");
    }

    /*//////////////////////////////////////////////////////////////////////
                                   TAKER
    //////////////////////////////////////////////////////////////////////*/

    function test_gas_openTaker() public {
        skip(1 hours);

        // 1h idle: pays full accrual + rate refresh.
        address t1 = _approvedTaker(TAKER_1_MARGIN);
        vm.prank(t1);
        perp.openTaker(OpenTakerParams(t1, TAKER_1_MARGIN, 0.4e6, type(uint256).max, type(uint256).max, EXPIRE_AFTER));
        _g("openTaker_long_idle1h");

        // Same block: accrual is a no-op; isolates the pure open cost.
        address t2 = _approvedTaker(TAKER_1_MARGIN);
        vm.prank(t2);
        perp.openTaker(OpenTakerParams(t2, TAKER_1_MARGIN, 0.4e6, type(uint256).max, type(uint256).max, EXPIRE_AFTER));
        _g("openTaker_long_sameBlock");

        skip(1 hours);
        address t3 = _approvedTaker(TAKER_2_MARGIN);
        vm.prank(t3);
        perp.openTaker(OpenTakerParams(t3, TAKER_2_MARGIN, -0.4e6, 0, type(uint256).max, EXPIRE_AFTER));
        _g("openTaker_short_idle1h");
    }

    function test_gas_adjustTaker() public {
        (uint256 posId, address holder) = _openFundedTaker(20e6, 0.4e6);

        skip(1 hours);
        deal(USDC, holder, 10e6);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), 10e6);
        perp.adjustTaker(AdjustTakerParams(posId, 0, 0.2e6, type(uint256).max, type(uint256).max, false, EXPIRE_AFTER));
        vm.stopPrank();
        _g("adjustTaker_increase_idle1h");

        skip(1 hours);
        vm.prank(holder);
        perp.adjustTaker(AdjustTakerParams(posId, 0, -0.3e6, 0, type(uint256).max, true, EXPIRE_AFTER));
        _g("adjustTaker_partialClose_idle1h");

        skip(1 hours);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), 5e6);
        perp.adjustTaker(AdjustTakerParams(posId, 5e6, 0, 0, 0, false, EXPIRE_AFTER));
        vm.stopPrank();
        _g("adjustTaker_addMargin_idle1h");

        skip(1 hours);
        vm.prank(holder);
        perp.adjustTaker(AdjustTakerParams(posId, -2e6, 0, 0, 0, false, EXPIRE_AFTER));
        _g("adjustTaker_withdrawMargin_instant_idle1h");

        skip(1 hours);
        int256 remaining = position(perp, posId).delta.amount0();
        vm.prank(holder);
        perp.adjustTaker(AdjustTakerParams(posId, 0, -remaining, 0, type(uint256).max, true, EXPIRE_AFTER));
        _g("adjustTaker_fullClose_idle1h");
        require(perp.positionOwner(posId) == address(0), "expected full close");
    }

    /*//////////////////////////////////////////////////////////////////////
                                   MAKER
    //////////////////////////////////////////////////////////////////////*/

    function test_gas_openMaker() public {
        skip(1 hours);

        // Fresh range: both boundary ticks uninitialized.
        _openFundedMaker(37800, 40200, 50000000, 100e6);
        _g("openMaker_newTicks_idle1h");

        // Same range as maker1: boundary ticks already initialized.
        OpenMakerParams memory p = maker1Params;
        p.holder = _fundedAddr();
        _openFundedMakerP(p);
        _g("openMaker_existingTicks_sameBlock");

        // New ticks, same block (isolate accrual delta on the maker path).
        _openFundedMaker(37860, 40260, 50000000, 100e6);
        _g("openMaker_newTicks_sameBlock");
    }

    function test_gas_adjustMaker_flat() public {
        // No taker flow: maker carries no inventory skew.
        uint256 posId = _openFundedMaker(37800, 40200, 50000000, 100e6);
        address holder = perp.positionOwner(posId);

        skip(1 hours);
        deal(USDC, holder, 50e6);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), 50e6);
        perp.adjustMaker(AdjustMakerParams(posId, 50e6, 25000000, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER));
        vm.stopPrank();
        _g("adjustMaker_addLiquidity_idle1h");

        skip(1 hours);
        vm.prank(holder);
        perp.adjustMaker(AdjustMakerParams(posId, 0, -25000000, 0, 0, EXPIRE_AFTER));
        _g("adjustMaker_removePartial_idle1h");

        skip(1 hours);
        uint128 liq = makerDetails(perp, posId).liquidity;
        vm.prank(holder);
        perp.adjustMaker(AdjustMakerParams(posId, 0, -liq.toInt128(), 0, 0, EXPIRE_AFTER));
        _g("adjustMaker_fullClose_flat_idle1h");
        console2.log(
            "  fullClose_flat outcome:", perp.positionOwner(posId) == address(0) ? "closed" : "converted to taker"
        );
    }

    /// @dev The canonical active-maker rebalance with live taker flow: close old range (converts if
    /// residual inventory), flatten the residual, reopen at a new range.
    function test_gas_makerRebalance_withInventory() public {
        // Taker flow so the maker holds skewed inventory.
        _openFundedTaker(20e6, 0.4e6);
        skip(1 hours);

        uint256 posId = maker1Id;
        address holder = perp.positionOwner(posId);
        uint128 liq = makerDetails(perp, posId).liquidity;

        uint256 total;
        vm.prank(holder);
        perp.adjustMaker(AdjustMakerParams(posId, 0, -liq.toInt128(), 0, 0, EXPIRE_AFTER));
        _g("rebalance_1_closeMaker");
        total += vm.lastCallGas().gasTotalUsed;

        bool converted = perp.positionOwner(posId) != address(0);
        console2.log("  close outcome converted:", converted);
        if (converted) {
            int256 residual = position(perp, posId).delta.amount0();
            vm.prank(holder);
            perp.adjustTaker(
                AdjustTakerParams(
                    posId, 0, -residual, residual > 0 ? 0 : type(uint256).max, type(uint256).max, true, EXPIRE_AFTER
                )
            );
            _g("rebalance_2_flattenResidualTaker");
            total += vm.lastCallGas().gasTotalUsed;
        }

        // Reopen one spacing higher (new ticks, the common case for a rebalance).
        _openFundedMaker(
            maker1Params.tickLower + TICK_SPACING, maker1Params.tickUpper + TICK_SPACING, MAKER_1_LIQUIDITY, 100e6
        );
        _g("rebalance_3_reopenMaker_newRange");
        total += vm.lastCallGas().gasTotalUsed;
        console2.log("GAS|rebalance_TOTAL|", total, 0);
    }

    /*//////////////////////////////////////////////////////////////////////
                        BATCHED MARCH (MIRROR-MAKER SHAPE)
    //////////////////////////////////////////////////////////////////////*/

    /// @dev The mirror maker's rebalance ("march") is N adjustMaker calls, today sent as one tx per
    /// band. This measures the same march batched through a contract account: one tx, legs 2..N warm.
    function test_gas_batchedMarch() public {
        MarchBatcher batcher = new MarchBatcher(perp);
        deal(USDC, address(batcher), 1000e6);

        // Ladder of 7 adjacent 90-tick rungs around the current tick (~39122), mirror-maker shape.
        OpenMakerParams[] memory opens = new OpenMakerParams[](7);
        for (uint256 i; i < 7; ++i) {
            int24 lower = int24(38850 + int256(i) * 90);
            opens[i] = OpenMakerParams(
                address(batcher), 30e6, lower, lower + 90, 50000000, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER
            );
        }
        skip(1 hours);
        uint256[] memory ids = batcher.openLadder(opens);
        _g("march_open7rungs_batched");

        skip(1 hours);
        // Single-band adjust through the batcher (batch of 1), for the marginal-cost baseline.
        AdjustMakerParams[] memory one = new AdjustMakerParams[](1);
        one[0] = AdjustMakerParams(ids[6], 0, 10000000, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER);
        batcher.march(one);
        _g("march_1band");

        skip(1 hours);
        // Mirror-march shape: drain 20% from the 3 far rungs, rethicken the 3 near ones. One tx.
        AdjustMakerParams[] memory acts = new AdjustMakerParams[](6);
        for (uint256 i; i < 3; ++i) {
            acts[i] = AdjustMakerParams(ids[i], 0, -10000000, 0, 0, EXPIRE_AFTER);
        }
        for (uint256 i; i < 3; ++i) {
            acts[3 + i] = AdjustMakerParams(ids[3 + i], 0, 10000000, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER);
        }
        batcher.march(acts);
        _g("march_6bands_batched");
    }

    /*//////////////////////////////////////////////////////////////////////
                             TICK-CROSSING SCALING
    //////////////////////////////////////////////////////////////////////*/

    /// @dev Ladder of narrow ranges above the price; increasing taker sizes cross more initialized
    /// ticks. Logs (gas, startTick, endTick) so the per-tick marginal cost can be fit offline.
    function test_gas_openTaker_tickCrossings() public {
        // Deep below-price liquidity so long OI always has close capacity.
        _openFundedMaker(38100, 39090, 2000000000, 800e6);
        // Ladder: 8 initialized ticks above the current price (~39120), each range ~0.1 perp deep.
        _openFundedMaker(39570, 39600, 500000000, 25e6);
        _openFundedMaker(39630, 39660, 500000000, 25e6);
        _openFundedMaker(39690, 39720, 500000000, 25e6);
        _openFundedMaker(39750, 39780, 500000000, 25e6);
        skip(1 hours);
        perp.touch();

        int256[6] memory sizes = [int256(0.2e6), 1.2e6, 1.35e6, 1.5e6, 1.65e6, 1.8e6];
        for (uint256 i; i < sizes.length; ++i) {
            (int24 tickBefore,,,) = perp.poolState();
            address t = _approvedTaker(400e6);
            vm.prank(t);
            perp.openTaker(OpenTakerParams(t, 400e6, sizes[i], type(uint256).max, type(uint256).max, EXPIRE_AFTER));
            _g(string.concat("openTaker_ladder_", vm.toString(sizes[i])));
            (int24 tickAfter,,,) = perp.poolState();
            console2.log("  ticksCrossed:", _crossedInitialized(tickBefore, tickAfter));

            // Reset price by closing immediately (not measured).
            uint256 posId = perp.nextPosId() - 1;
            vm.prank(t);
            perp.adjustTaker(AdjustTakerParams(posId, 0, -sizes[i], 0, type(uint256).max, true, EXPIRE_AFTER));
        }
    }

    function _crossedInitialized(int24 fromTick, int24 toTick) internal pure returns (uint256 n) {
        // Initialized boundary ticks above the starting price in the ladder market.
        int24[9] memory bounds = [int24(39540), 39570, 39600, 39630, 39660, 39690, 39720, 39750, 39780];
        for (uint256 i; i < bounds.length; ++i) {
            if (bounds[i] > fromTick && bounds[i] <= toTick) ++n;
        }
    }

    /*//////////////////////////////////////////////////////////////////////
                          LIQUIDATION / BACKSTOP
    //////////////////////////////////////////////////////////////////////*/

    function test_gas_liquidateTaker() public {
        (uint256 posId,) = _openFundedTaker(8e6, 1e6); // thin margin long

        // Crash the index until liquidatable.
        uint256 idx = INITIAL_INDEX;
        for (uint256 i; i < 40; ++i) {
            idx = idx * 95 / 100;
            updateBeacon(idx);
            skip(10 minutes);
            perp.touch();
            if (perp.previewPosition(posId).liquidatable) break;
        }
        require(perp.previewPosition(posId).liquidatable, "not liquidatable");

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, 1e6);
        _g("liquidateTaker_full");
    }

    function test_gas_backstopTaker() public {
        (uint256 posId,) = _openFundedTaker(8e6, 1e6);

        uint256 idx = INITIAL_INDEX;
        for (uint256 i; i < 60; ++i) {
            idx = idx * 95 / 100;
            updateBeacon(idx);
            skip(10 minutes);
            perp.touch();
            if (perp.previewPosition(posId).backstoppable) break;
        }
        require(perp.previewPosition(posId).backstoppable, "not backstoppable");

        address rescuer = _fundedAddr();
        deal(USDC, rescuer, BACKSTOP_MARGIN);
        vm.startPrank(rescuer);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopTaker(posId, BACKSTOP_MARGIN, rescuer, EXPIRE_AFTER);
        vm.stopPrank();
        _g("backstopTaker");
    }

    function test_gas_liquidateMaker() public {
        // Deep below-price maker so the long OI keeps close capacity when maker1 is removed, and a deep
        // above-price maker so the residual short the liquidation converts to a taker has close capacity.
        _openFundedMaker(38100, 39090, 2000000000, 800e6);
        _openFundedMaker(39600, 40200, 500000000, 160e6);
        // Taker buys through the maker (maker ends up short perp), then pump the index: the maker's
        // short loses without bound while its USD inventory (the health denominator) stays put.
        _openFundedTaker(60e6, 1.2e6);

        uint256 idx = INITIAL_INDEX;
        bool liquidatable;
        for (uint256 i; i < 60; ++i) {
            idx = idx * 105 / 100;
            updateBeacon(idx);
            skip(10 minutes);
            perp.touch();
            if (perp.previewPosition(maker1Id).liquidatable) {
                liquidatable = true;
                break;
            }
        }
        require(liquidatable, "maker not liquidatable");

        uint128 liq = makerDetails(perp, maker1Id).liquidity;
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(maker1Id, LIQUIDATION_FEE_RECIPIENT, liq);
        _g("liquidateMaker_full");
    }

    /*//////////////////////////////////////////////////////////////////////
                        WITHDRAWALS / MISC / ADMIN
    //////////////////////////////////////////////////////////////////////*/

    function test_gas_withdrawQueued() public {
        // Market with a tight egress bucket: every payout escrows as a claim.
        Perp tight = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("tight"),
                WithdrawalConfig({capacity: 1, refillPerSecond: 0, challengeWindow: 1 hours})
            )
        );
        Perp main = perp;
        perp = tight;
        _openFundedMakerP(maker1Params);
        (uint256 posId, address holder) = _openFundedTaker(20e6, 0.4e6);
        perp = main;

        skip(1 hours);
        vm.prank(holder);
        tight.adjustTaker(AdjustTakerParams(posId, -2e6, 0, 0, 0, false, EXPIRE_AFTER));
        _g("adjustTaker_withdrawMargin_queued");

        WithdrawalController controller = WithdrawalController(tight.withdrawalController());
        skip(1 hours + 1);
        controller.release(1);
        _g("withdrawalController_release");
    }

    function test_gas_misc() public {
        _openFundedTaker(20e6, 0.4e6); // generate some creator/protocol fees
        skip(1 hours);

        vm.prank(PERP_OWNER);
        perp.setPermissionlessDonationsEnabled(true);
        deal(USDC, DONOR, DONATION_AMOUNT);
        vm.startPrank(DONOR);
        USDC.safeApprove(address(perp), DONATION_AMOUNT);
        perp.donate(DONATION_AMOUNT);
        vm.stopPrank();
        _g("donate");

        vm.prank(PERP_OWNER);
        perp.collectCreatorFees(FEE_RECIPIENT);
        _g("collectCreatorFees");

        perp.syncProtocolFee();
        _g("syncProtocolFee");
    }

    /*//////////////////////////////////////////////////////////////////////
                        THEORETICAL FLOOR: BARE V4 POOL
    //////////////////////////////////////////////////////////////////////*/

    /// @dev A plain V4 pool with the same shape (fee 0, spacing 30, same price/liquidity) and no hook,
    /// driven through v4-core's test routers with ERC20 settlement. This is the "raw AMM engine" cost
    /// that any design on top of V4 must pay.
    function test_gas_floor_bareV4() public {
        TestnetUSDC tokenA = new TestnetUSDC(address(this));
        TestnetUSDC tokenB = new TestnetUSDC(address(this));
        (Currency c0, Currency c1) = address(tokenA) < address(tokenB)
            ? (Currency.wrap(address(tokenA)), Currency.wrap(address(tokenB)))
            : (Currency.wrap(address(tokenB)), Currency.wrap(address(tokenA)));

        PoolKey memory key =
            PoolKey({currency0: c0, currency1: c1, fee: 0, tickSpacing: TICK_SPACING, hooks: IHooks(address(0))});
        (, uint160 sqrtPrice,,) = perp.poolState();
        POOL_MANAGER.initialize(key, sqrtPrice);

        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(POOL_MANAGER);
        PoolSwapTest swapRouter = new PoolSwapTest(POOL_MANAGER);
        tokenA.mint(address(this), type(uint128).max);
        tokenB.mint(address(this), type(uint128).max);
        tokenA.approve(address(lpRouter), type(uint256).max);
        tokenB.approve(address(lpRouter), type(uint256).max);
        tokenA.approve(address(swapRouter), type(uint256).max);
        tokenB.approve(address(swapRouter), type(uint256).max);

        // Same shape as maker1 + the ladder.
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, int256(uint256(MAKER_1_LIQUIDITY)), 0),
            ""
        );
        _g("v4_addLiquidity_newTicks");
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, int256(uint256(MAKER_1_LIQUIDITY)), 0),
            ""
        );
        _g("v4_addLiquidity_existingTicks");
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(39570, 39600, 40000000, 0), "");

        PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings(false, false);

        // Small exact-out buy of token0, no initialized tick crossed.
        swapRouter.swap(key, SwapParams(false, 0.2e6, TickMath.MAX_SQRT_PRICE - 1), settings, "");
        _g("v4_swap_small_noCross");

        // Larger buy: crosses maker1 upper (39540) and the ladder tick (39570).
        swapRouter.swap(key, SwapParams(false, 1.2e6, TickMath.MAX_SQRT_PRICE - 1), settings, "");
        _g("v4_swap_cross2ticks");

        // Sell back (no cross after the price reset above; measures the opposite direction warm-path).
        swapRouter.swap(key, SwapParams(true, -0.1e6, TickMath.MIN_SQRT_PRICE + 1), settings, "");
        _g("v4_swap_small_sell");

        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, -int256(uint256(MAKER_1_LIQUIDITY)), 0),
            ""
        );
        _g("v4_removeLiquidity_partialOfRange");

        // Component: one cold USDC transferFrom (solady ERC20; real Arbitrum USDC is a proxied
        // FiatToken and costs more -- see report).
        address spender = _fundedAddr();
        deal(USDC, address(this), 100e6);
        USDC.safeApprove(spender, 100e6);
        vm.prank(spender);
        TestnetUSDC(USDC).transferFrom(address(this), spender, 10e6);
        _g("component_usdcTransferFrom");
    }
}
