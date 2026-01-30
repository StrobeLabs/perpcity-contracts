// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";

import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import "../src/libraries/Constants.sol";
import {UniV4Router} from "../src/libraries/UniV4Router.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {ITwAvg} from "@strobe/beacons/src/interfaces/ITwAvg.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ERC721} from "solady/tokens/ERC721.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

contract OpenMakerPositionTest is PerpManagerTestBase {
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    function testFuzz_OpenMakerPosition(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        uint160 expectedSqrtPriceX96 = bound(
            perpInputs.startingSqrtPriceX96,
            MIN_SQRT_PRICE_X96,
            MAX_SQRT_PRICE_X96
        ).toUint160();
        (uint256 amount0, uint256 amount1) = getBalanceDelta(
            perpId,
            params.tickLower,
            params.tickUpper,
            params.liquidity
        );
        uint256 openTimestamp = this.time();
        uint256 lockupPeriod = lockup.lockupPeriod(config(perpId));
        (uint128 longOIBefore, uint128 shortOIBefore) = perpManager
            .takerOpenInterest(perpId);
        uint128 insuranceBefore = perpManager.insurance(perpId);
        uint256 callerBalanceBefore = usdc.balanceOf(openMakerInputs.caller);
        uint256 perpVaultBalanceBefore = usdc.balanceOf(
            address(config(perpId).vault)
        );
        uint256 perpManagerBalanceBefore = usdc.balanceOf(address(perpManager));
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios)
            .marginRatios(config(perpId), true);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, params);

        // position checks
        {
            IPerpManager.Position memory position = pos(posId);

            assertEq(PoolId.unwrap(position.perpId), PoolId.unwrap(perpId));
            assertEq(position.margin, params.margin);
            assertEq(position.entryPerpDelta, -amount0.toInt256());
            assertEq(position.entryUsdDelta, -amount1.toInt256());
            assertEq(position.marginRatios.min, mrs.min);
            assertEq(position.marginRatios.max, mrs.max);
            assertEq(
                position.makerDetails.unlockTimestamp,
                openTimestamp + lockupPeriod
            );
            assertEq(position.makerDetails.tickLower, params.tickLower);
            assertEq(position.makerDetails.tickUpper, params.tickUpper);
            assertEq(position.makerDetails.liquidity, params.liquidity);
            assertEq(position.entryCumlFundingX96, 0);
            assertEq(position.entryCumlBadDebtX96, 0);
            assertEq(position.entryCumlUtilizationX96, 0);
            assertEq(position.makerDetails.entryCumlFundingBelowX96, 0);
            assertEq(position.makerDetails.entryCumlFundingWithinX96, 0);
            assertEq(
                position.makerDetails.entryCumlFundingDivSqrtPWithinX96,
                0
            );
        }

        // pool / perp state checks
        {
            (uint160 sqrtPriceAfterX96, , , ) = slot0(perpId);
            uint256 twAvgSqrtPriceAfterX96 = perpManager
                .timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
            uint256 twAvgMarkX96 = twAvgSqrtPriceAfterX96.fullMulDiv(
                twAvgSqrtPriceAfterX96,
                UINT_Q96
            );
            uint256 twAvgIndexX96 = ITwAvg(beacon).twAvg(TWAVG_WINDOW);
            int256 fundingPerSecondAfter = (twAvgMarkX96.toInt256() -
                twAvgIndexX96.toInt256()) / INTERVAL.toInt256();
            (uint128 longOIAfter, uint128 shortOIAfter) = perpManager
                .takerOpenInterest(perpId);

            assertEq(sqrtPriceAfterX96, expectedSqrtPriceX96);
            assertEq(
                perpManager.fundingPerSecondX96(perpId),
                fundingPerSecondAfter
            );
            assertEq(longOIAfter, longOIBefore);
            assertEq(shortOIAfter, shortOIBefore);
            assertEq(perpManager.insurance(perpId), insuranceBefore);
        }

        // balance checks
        {
            uint256 expectedCallerBalance = callerBalanceBefore - params.margin;
            uint256 expectedPerpVaultBalance = perpVaultBalanceBefore +
                params.margin;

            assertEq(
                usdc.balanceOf(openMakerInputs.caller),
                expectedCallerBalance
            );
            assertEq(
                usdc.balanceOf(address(config(perpId).vault)),
                expectedPerpVaultBalance
            );
            assertEq(
                usdc.balanceOf(address(perpManager)),
                perpManagerBalanceBefore
            );
        }
    }

    function testFuzz_OpenMakerPosition_Reverts_PerpDoesNotExist(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        PoolId nonexistentPerpId = PoolId.wrap(
            keccak256(abi.encode("nonexistent perp id"))
        );
        vm.assume(PoolId.unwrap(nonexistentPerpId) != PoolId.unwrap(perpId));

        vm.expectRevert(IPerpManager.PerpDoesNotExist.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(nonexistentPerpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TransferToZeroAddress(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        params.holder = address(0);

        vm.expectRevert(ERC721.TransferToZeroAddress.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_ZeroLiquidity(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        params.liquidity = 0;

        vm.expectRevert(IPerpManager.ZeroLiquidity.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TicksMisordered(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        (params.tickLower, params.tickUpper) = (
            params.tickUpper,
            params.tickLower
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                Pool.TicksMisordered.selector,
                params.tickLower,
                params.tickUpper
            )
        );
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TicksOutOfBounds_TickLower(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        params.tickLower = bound(
            params.tickLower,
            type(int24).min,
            MIN_TICK - 1
        ).toInt24();

        vm.expectRevert(IPerpManager.TicksOutOfBounds.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TicksOutOfBounds_TickUpper(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        params.tickUpper = bound(
            params.tickUpper,
            MAX_TICK + 1,
            type(int24).max
        ).toInt24();

        vm.expectRevert(IPerpManager.TicksOutOfBounds.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TickLiquidityOverflow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        uint128 maxLiquidityPerTick = Pool.tickSpacingToMaxLiquidityPerTick(
            TICK_SPACING
        );
        // params.tickUpper = params.tickLower + TICK_SPACING;
        params.liquidity =
            maxLiquidityPerTick.toUint120() *
            uint24(TICK_SPACING) +
            1;
        params.liquidity = bound(
            params.liquidity,
            maxLiquidityPerTick + 1,
            type(uint120).max
        ).toUint120();

        vm.expectRevert(
            abi.encodeWithSelector(
                Pool.TickLiquidityOverflow.selector,
                params.tickLower
            )
        );
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TickMisaligned_TickLower(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        int24 offset = bound(params.tickLower, 1, TICK_SPACING - 1).toInt24();
        params.tickLower += offset;

        vm.expectRevert(
            abi.encodeWithSelector(
                TickBitmap.TickMisaligned.selector,
                params.tickLower,
                TICK_SPACING
            )
        );
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TickMisaligned_TickUpper(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        int24 offset = bound(params.tickUpper, 1, TICK_SPACING - 1).toInt24();
        params.tickUpper -= offset;

        vm.expectRevert(
            abi.encodeWithSelector(
                TickBitmap.TickMisaligned.selector,
                params.tickUpper,
                TICK_SPACING
            )
        );
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_MaximumAmountExceeded_Amount0(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        (uint256 amount0, ) = getBalanceDelta(
            perpId,
            params.tickLower,
            params.tickUpper,
            params.liquidity
        );
        vm.assume(amount0 > 0);

        params.maxAmt0In = bound(params.maxAmt0In, 0, amount0 - 1).toUint128();

        vm.expectRevert(
            abi.encodeWithSelector(
                UniV4Router.MaximumAmountExceeded.selector,
                params.maxAmt0In,
                amount0
            )
        );
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_MaximumAmountExceeded_Amount1(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        (, uint256 amount1) = getBalanceDelta(
            perpId,
            params.tickLower,
            params.tickUpper,
            params.liquidity
        );
        vm.assume(amount1 > 0);

        params.maxAmt1In = bound(params.maxAmt1In, 0, amount1 - 1).toUint128();

        vm.expectRevert(
            abi.encodeWithSelector(
                UniV4Router.MaximumAmountExceeded.selector,
                params.maxAmt1In,
                amount1
            )
        );
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_TransferFromFailed(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        uint256 allowance = bound(params.margin, 0, params.margin - 1);
        vm.prank(openMakerInputs.caller);
        usdc.approve(address(perpManager), allowance);

        vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_InvalidMargin(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        params.margin = bound(params.margin, 0, MIN_OPENING_MARGIN - 1)
            .toUint128();

        vm.expectRevert(IPerpManager.InvalidMargin.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_InvalidMarginRatio_TooLow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios)
            .marginRatios(config(perpId), true);
        uint24 targetMarginRatio = bound(
            openMakerInputs.marginRatio,
            1,
            mrs.min - 1
        ).toUint24();

        uint256 liquidityVal = params.margin.fullMulDiv(
            SCALE_1E6,
            targetMarginRatio
        );
        (uint128 liquidity, ) = estimateLiquidityFromValue(
            perpId,
            params.tickLower,
            params.tickUpper,
            liquidityVal
        );
        params.liquidity = liquidity.toUint120();

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }

    function testFuzz_OpenMakerPosition_Reverts_InvalidMarginRatio_TooHigh(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(
            perpId,
            openMakerInputs
        );
        mintAndApprove(openMakerInputs.caller, params.margin);

        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios)
            .marginRatios(config(perpId), true);
        uint24 targetMarginRatio = bound(
            openMakerInputs.marginRatio,
            mrs.max + 1,
            type(uint24).max
        ).toUint24();

        uint256 liquidityVal = params.margin.fullMulDiv(
            SCALE_1E6,
            targetMarginRatio
        );
        (uint128 liquidity, ) = estimateLiquidityFromValue(
            perpId,
            params.tickLower,
            params.tickUpper,
            liquidityVal
        );
        params.liquidity = liquidity.toUint120();

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(openMakerInputs.caller);
        perpManager.openMakerPos(perpId, params);
    }
}
