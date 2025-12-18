// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import "../src/libraries/Constants.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {UniV4Router} from "../src/libraries/UniV4Router.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {console2} from "forge-std/console2.sol";
import {ERC721} from "solady/tokens/ERC721.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

contract MakerPositionTest is PerpManagerTestBase {
    /// @dev beacon and modules are always registered and perp is always created
    ///      params are also heavily bounded for higher success rate
    function testFuzz_OpenMakerPosition(
        uint256 initialBeaconIndexX96,
        uint16 initialBeaconCardinalityCap,
        address perpCreator,
        uint160 startingSqrtPriceX96,
        address caller,
        address holder,
        int24 tickLower,
        int24 tickUpper,
        uint24 marginRatio,
        uint128 margin,
        uint128 maxAmt0In,
        uint128 maxAmt1In
    ) public {
        vm.assume(perpCreator != address(0));
        vm.assume(holder != address(0));
        startingSqrtPriceX96 = uint160(bound(startingSqrtPriceX96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: initialBeaconIndexX96,
                initialBeaconCardinalityCap: initialBeaconCardinalityCap,
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: perpCreator,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );

        tickLower = int24(bound(tickLower, MIN_TICK - 1, MAX_TICK - TICK_SPACING));
        tickLower = (tickLower / TICK_SPACING) * TICK_SPACING;

        tickUpper = int24(bound(tickUpper, tickLower + TICK_SPACING, MAX_TICK + 1));
        tickUpper = (tickUpper / TICK_SPACING) * TICK_SPACING;

        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        IMarginRatios.MarginRatios memory marginRatios = IMarginRatios(marginRatios).marginRatios(config(perpId), true);
        uint24 minMarginRatio = marginRatios.min;
        uint24 maxMarginRatio = marginRatios.max;

        marginRatio = uint24(bound(marginRatio, minMarginRatio - 1, maxMarginRatio + 1));
        margin = uint128(bound(margin, MIN_OPENING_MARGIN - 1, type(uint64).max));

        uint256 liquidityVal = FixedPointMathLib.fullMulDiv(margin, SCALE_1E6, marginRatio);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(sqrtPriceLowerX96, sqrtPriceUpperX96, liquidityVal);
        if (liquidity > type(uint120).max) liquidity = type(uint120).max;

        (, int24 tick,,) = slot0(perpId);
        BalanceDelta delta;
        int128 liquidityDelta = int128(liquidity);

        if (tick < tickLower) {
            // current tick is below the passed range; liquidity can only become in range by crossing from left to
            // right, when we'll need _more_ currency0 (it's becoming more valuable) so user must provide it
            delta = toBalanceDelta(
                int128(SqrtPriceMath.getAmount0Delta(
                    TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta
                )),
                0
            );
        } else if (tick < tickUpper) {
            delta = toBalanceDelta(
                int128(SqrtPriceMath.getAmount0Delta(startingSqrtPriceX96, TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta)
                ),
                int128(SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(tickLower), startingSqrtPriceX96, liquidityDelta)
                )
            );
        } else {
            // current tick is above the passed range; liquidity can only become in range by crossing from right to
            // left, when we'll need _more_ currency1 (it's becoming more valuable) so user must provide it
            delta = toBalanceDelta(
                0,
                int128(SqrtPriceMath.getAmount1Delta(
                    TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta
                ))
            );
        }

        uint256 amount0 = delta.amount0() > 0 ? uint128(delta.amount0()) : uint128(-delta.amount0());
        uint256 amount1 = delta.amount1() > 0 ? uint128(delta.amount1()) : uint128(-delta.amount1());

        uint256 priceX96 = FixedPointMathLib.fullMulDiv(startingSqrtPriceX96, startingSqrtPriceX96, UINT_Q96);
        uint256 actualLiquidityVal = FixedPointMathLib.fullMulDiv(amount0, priceX96, UINT_Q96) + amount1;
        uint256 actualMarginRatio = FixedPointMathLib.fullMulDiv(margin, SCALE_1E6, actualLiquidityVal + 1);

        maxAmt0In = uint128(bound(maxAmt0In, amount0 > 0 ? amount0 - 1: amount0, type(uint128).max));
        maxAmt1In = uint128(bound(maxAmt1In, amount1 > 0 ? amount1 - 1: amount1, type(uint128).max));

        IPerpManager.OpenMakerPositionParams memory params = IPerpManager.OpenMakerPositionParams({
            holder: holder,
            margin: margin,
            liquidity: uint120(liquidity),
            tickLower: tickLower,
            tickUpper: tickUpper,
            maxAmt0In: maxAmt0In,
            maxAmt1In: maxAmt1In
        });

        mintAndApprove(caller, params.margin);

        if (amount0 > maxAmt0In) {
            vm.expectRevert(abi.encodeWithSelector(UniV4Router.MaximumAmountExceeded.selector, maxAmt0In, amount0));
        } else if (amount1 > maxAmt1In) {
            vm.expectRevert(abi.encodeWithSelector(UniV4Router.MaximumAmountExceeded.selector, maxAmt1In, amount1));
        } else if (liquidity > Pool.tickSpacingToMaxLiquidityPerTick(TICK_SPACING)) {
            vm.expectRevert(abi.encodeWithSelector(Pool.TickLiquidityOverflow.selector, tickLower));
        } else if (margin < MIN_OPENING_MARGIN) {
            vm.expectRevert(IPerpManager.InvalidMargin.selector);
        } else if (actualMarginRatio < minMarginRatio || actualMarginRatio > maxMarginRatio) {
            vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        }

        vm.prank(caller);
        uint256 posId = perpManager.openMakerPos(perpId, params);

        console2.log("posId", posId);
        console2.log();

        // TODO asserts on success
    }

    function test_OpenMakerPosition_Reverts_PerpDoesNotExist() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        vm.expectRevert(IPerpManager.PerpDoesNotExist.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TransferToZeroAddress() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        params.holder = address(0);

        vm.expectRevert(ERC721.TransferToZeroAddress.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_ZeroLiquidity() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        params.liquidity = 0;

        vm.expectRevert(IPerpManager.ZeroLiquidity.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TicksMisordered() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        (params.tickLower, params.tickUpper) = (params.tickUpper, params.tickLower);

        vm.expectRevert(abi.encodeWithSelector(Pool.TicksMisordered.selector, params.tickLower, params.tickUpper));
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TicksOutOfBounds_TickLower() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        params.tickLower = int24(bound(vm.randomInt(), type(int24).min, MIN_TICK - 1));

        vm.expectRevert(IPerpManager.TicksOutOfBounds.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TicksOutOfBounds_TickUpper() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        params.tickUpper = int24(bound(vm.randomInt(), MAX_TICK + 1, type(int24).max));

        vm.expectRevert(IPerpManager.TicksOutOfBounds.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TickLiquidityOverflow() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        uint128 maxLiquidityPerTick = Pool.tickSpacingToMaxLiquidityPerTick(TICK_SPACING);
        params.tickUpper = params.tickLower + TICK_SPACING;
        params.liquidity = uint120(maxLiquidityPerTick) * uint24(TICK_SPACING) + 1;

        vm.expectRevert(abi.encodeWithSelector(Pool.TickLiquidityOverflow.selector, params.tickLower));
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TickMisaligned_TickUpper() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        int24 offset = int24(uint24(vm.randomUint(1, uint24(TICK_SPACING - 1))));
        params.tickUpper -= offset;

        vm.expectRevert(abi.encodeWithSelector(TickBitmap.TickMisaligned.selector, params.tickUpper, TICK_SPACING));
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TickMisaligned_TickLower() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        int24 offset = int24(uint24(vm.randomUint(1, uint24(TICK_SPACING - 1))));
        params.tickLower += offset;

        vm.expectRevert(abi.encodeWithSelector(TickBitmap.TickMisaligned.selector, params.tickLower, TICK_SPACING));
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_MaximumAmountExceeded_Amount0() public {
        uint160 sqrtPriceX96 = uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: sqrtPriceX96
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        (uint256 amount0,) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(params.tickLower),
            TickMath.getSqrtPriceAtTick(params.tickUpper),
            params.liquidity
        );

        // if amount0 is 0, range is below current price, so maxAmount0In is irrelevant
        // we adjust range to ensure amount0 > 0
        if (amount0 == 0) {
            int24 newTickUpper = TickMath.getTickAtSqrtPrice(sqrtPriceX96) + TICK_SPACING;
            params.tickUpper = newTickUpper / TICK_SPACING * TICK_SPACING;
            (amount0,) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtPriceX96,
                TickMath.getSqrtPriceAtTick(params.tickLower),
                TickMath.getSqrtPriceAtTick(params.tickUpper),
                params.liquidity
            );
        }

        params.maxAmt0In = uint128(vm.randomUint(0, amount0 - 1));

        vm.expectRevert(abi.encodeWithSelector(UniV4Router.MaximumAmountExceeded.selector, params.maxAmt0In, amount0));
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_MaximumAmountExceeded_Amount1() public {
        uint160 sqrtPriceX96 = uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: sqrtPriceX96
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        (, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(params.tickLower),
            TickMath.getSqrtPriceAtTick(params.tickUpper),
            params.liquidity
        );

        // if amount1 is 0, range is above current price, so maxAmount1In is irrelevant
        // we adjust range to ensure amount1 > 0
        if (amount1 == 0) {
            int24 newTickLower = TickMath.getTickAtSqrtPrice(sqrtPriceX96) - TICK_SPACING;
            params.tickLower = newTickLower / TICK_SPACING * TICK_SPACING;
            (, amount1) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtPriceX96,
                TickMath.getSqrtPriceAtTick(params.tickLower),
                TickMath.getSqrtPriceAtTick(params.tickUpper),
                params.liquidity
            );
        }

        params.maxAmt1In = uint128(vm.randomUint(0, amount1 - 1));

        vm.expectRevert(abi.encodeWithSelector(UniV4Router.MaximumAmountExceeded.selector, params.maxAmt1In, amount1));
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_TransferFromFailed() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);

        mintAndApprove(caller, params.margin);
        uint256 allowance = vm.randomUint(0, params.margin - 1);
        vm.prank(caller);
        usdc.approve(address(perpManager), allowance);

        vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_InvalidMargin() public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);

        params.margin = uint128(vm.randomUint(0, MIN_OPENING_MARGIN - 1));
        mintAndApprove(caller, params.margin);

        vm.expectRevert(IPerpManager.InvalidMargin.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_InvalidMarginRatio_TooLow() public {
        vm.skip(true);
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        IMarginRatios.MarginRatios memory marginRatios = IMarginRatios(marginRatios).marginRatios(config(perpId), true);
        uint24 targetMarginRatio = marginRatios.min - 1;
        uint256 newLiquidityVal = FixedPointMathLib.fullMulDiv(params.margin, SCALE_1E6, targetMarginRatio);
        uint256 newLiquidity = LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(params.tickLower), TickMath.getSqrtPriceAtTick(params.tickUpper), newLiquidityVal);
        if (newLiquidity > type(uint120).max) newLiquidity = type(uint120).max;
        params.liquidity = uint120(newLiquidity);

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    function test_OpenMakerPosition_Reverts_InvalidMarginRatio_TooHigh() public {
        vm.skip(true);
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        address caller = vm.randomAddress();
        IPerpManager.OpenMakerPositionParams memory params = validMakerPositionParams(perpId);
        mintAndApprove(caller, params.margin);

        IMarginRatios.MarginRatios memory marginRatios = IMarginRatios(marginRatios).marginRatios(config(perpId), true);
        uint24 targetMarginRatio = marginRatios.max + 1;
        uint256 newLiquidityVal = FixedPointMathLib.fullMulDiv(params.margin, SCALE_1E6, targetMarginRatio);
        uint256 newLiquidity = LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(params.tickLower), TickMath.getSqrtPriceAtTick(params.tickUpper), newLiquidityVal);
        if (newLiquidity > type(uint120).max) newLiquidity = type(uint120).max;
        params.liquidity = uint120(newLiquidity);

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(caller);
        perpManager.openMakerPos(perpId, params);
    }

    /* UTILITY */

    /// @dev produces params where margin is at most 2^64 - 1 (~$18.4 trillion) so ensure max liquidity is not exceeded
    function validMakerPositionParams(PoolId perpId) internal returns (IPerpManager.OpenMakerPositionParams memory) {
        address holder = vm.randomAddress();
        vm.assume(holder != address(0));

        int24 tickLower = int24(bound(vm.randomInt(), MIN_TICK, MAX_TICK - TICK_SPACING));
        tickLower = (tickLower / TICK_SPACING) * TICK_SPACING;
        int24 tickUpper = int24(bound(vm.randomInt(), tickLower + TICK_SPACING, MAX_TICK));
        tickUpper = (tickUpper / TICK_SPACING) * TICK_SPACING;

        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        IMarginRatios.MarginRatios memory marginRatios = IMarginRatios(marginRatios).marginRatios(config(perpId), true);
        uint24 minMarginRatio = marginRatios.min;
        uint24 maxMarginRatio = marginRatios.max;

        uint24 marginRatio = uint24(vm.randomUint(minMarginRatio, maxMarginRatio));
        uint128 margin = uint128(vm.randomUint(MIN_OPENING_MARGIN, type(uint64).max));
        uint256 liquidityVal = FixedPointMathLib.fullMulDiv(margin, SCALE_1E6, marginRatio);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(sqrtPriceLowerX96, sqrtPriceUpperX96, liquidityVal);
        if (liquidity > type(uint120).max) liquidity = type(uint120).max;

        return IPerpManager.OpenMakerPositionParams({
            holder: holder,
            margin: margin,
            liquidity: uint120(liquidity),
            tickLower: tickLower,
            tickUpper: tickUpper,
            maxAmt0In: type(uint128).max,
            maxAmt1In: type(uint128).max
        });
    }

    function mintAndApprove(address caller, uint256 amount) internal {
        deal(USDC, caller, amount);
        vm.prank(caller);
        usdc.approve(address(perpManager), amount);
    }
}
