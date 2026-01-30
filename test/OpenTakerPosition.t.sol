// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";

import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import "../src/libraries/Constants.sol";
import {UniV4Router} from "../src/libraries/UniV4Router.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {ITwAvg} from "@strobe/beacons/src/interfaces/ITwAvg.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

contract OpenTakerPositionTest is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    function testFuzz_OpenTakerPosition(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        (uint160 sqrtPriceBeforeX96, , , ) = slot0(perpId);
        uint256 callerBalanceBefore = usdc.balanceOf(openTakerInputs.caller);
        uint256 notional = params.margin.fullMulDiv(
            SCALE_1E6,
            params.marginRatio
        );
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(
            config(perpId)
        );
        uint24 protocolFee = perpManager.protocolFee();
        uint256 creatorFeeAmt = notional.fullMulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = notional.fullMulDiv(insuranceFee, SCALE_1E6);
        uint256 lpFeeAmt = notional.fullMulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = notional.fullMulDiv(protocolFee, SCALE_1E6);
        uint256 vaultBalanceBefore = usdc.balanceOf(
            address(config(perpId).vault)
        );
        uint256 perpManagerBalanceBefore = usdc.balanceOf(address(perpManager));
        uint256 creatorBalanceBefore = usdc.balanceOf(config(perpId).creator);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios)
            .marginRatios(config(perpId), false);
        (uint128 longOIBefore, uint128 shortOIBefore) = perpManager
            .takerOpenInterest(perpId);
        uint128 insuranceBefore = perpManager.insurance(perpId);

        vm.prank(openTakerInputs.caller);
        uint256 takerPosId = perpManager.openTakerPos(perpId, params);

        // position checks
        IPerpManager.Position memory position = pos(takerPosId);
        {
            int256 expectedAmt1Delta = params.isLong
                ? -notional.toInt256()
                : notional.toInt256();

            assertEq(PoolId.unwrap(position.perpId), PoolId.unwrap(perpId));
            assertEq(position.margin, params.margin);
            assertEq(position.entryUsdDelta, expectedAmt1Delta);
            assertEq(position.entryCumlFundingX96, 0);
            assertEq(position.entryCumlBadDebtX96, 0);
            assertEq(position.entryCumlUtilizationX96, 0);
            assertEq(position.marginRatios.min, mrs.min);
            assertEq(position.marginRatios.max, mrs.max);
            assertEq(position.makerDetails.unlockTimestamp, 0);
            assertEq(position.makerDetails.tickLower, 0);
            assertEq(position.makerDetails.tickUpper, 0);
            assertEq(position.makerDetails.liquidity, 0);
            assertEq(position.makerDetails.entryCumlFundingBelowX96, 0);
            assertEq(position.makerDetails.entryCumlFundingWithinX96, 0);
            assertEq(
                position.makerDetails.entryCumlFundingDivSqrtPWithinX96,
                0
            );
        }

        // balance checks
        {
            uint256 expectedBalanceOfCaller = callerBalanceBefore -
                params.margin -
                totalFees;
            if (config(perpId).creator == openTakerInputs.caller)
                expectedBalanceOfCaller += creatorFeeAmt;
            uint256 vaultBalanceAfter = usdc.balanceOf(
                address(config(perpId).vault)
            );
            uint256 expectedVaultBalance = vaultBalanceBefore +
                params.margin +
                insuranceFeeAmt +
                lpFeeAmt;
            uint256 perpManagerBalanceAfter = usdc.balanceOf(
                address(perpManager)
            );
            uint256 expectedPerpManagerBalance = perpManagerBalanceBefore +
                protocolFeeAmt;
            uint256 creatorBalanceAfter = usdc.balanceOf(
                config(perpId).creator
            );
            uint256 expectedCreatorBalance = creatorBalanceBefore +
                creatorFeeAmt;
            if (config(perpId).creator == openTakerInputs.caller)
                expectedCreatorBalance -= params.margin + totalFees;

            assertEq(
                usdc.balanceOf(openTakerInputs.caller),
                expectedBalanceOfCaller
            );
            assertEq(vaultBalanceAfter, expectedVaultBalance);
            assertEq(perpManagerBalanceAfter, expectedPerpManagerBalance);
            assertEq(creatorBalanceAfter, expectedCreatorBalance);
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
            int256 expectedFundingPerSecond = (twAvgMarkX96.toInt256() -
                twAvgIndexX96.toInt256()) / INTERVAL.toInt256();
            (uint128 longOIAfter, uint128 shortOIAfter) = perpManager
                .takerOpenInterest(perpId);
            uint256 expectedLongOI = params.isLong
                ? longOIBefore + position.entryPerpDelta.abs()
                : longOIBefore;
            uint256 expectedShortOI = !params.isLong
                ? shortOIBefore + position.entryPerpDelta.abs()
                : shortOIBefore;

            if (params.isLong) assertGt(sqrtPriceAfterX96, sqrtPriceBeforeX96);
            else assertLt(sqrtPriceAfterX96, sqrtPriceBeforeX96);
            assertEq(
                perpManager.fundingPerSecondX96(perpId),
                expectedFundingPerSecond
            );
            assertEq(
                perpManager.insurance(perpId),
                insuranceBefore + insuranceFeeAmt
            );
            assertEq(longOIAfter, expectedLongOI);
            assertEq(shortOIAfter, expectedShortOI);
        }
    }

    function testFuzz_OpenTakerPosition_Reverts_PerpDoesNotExist(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        PoolId nonexistentPerpId = PoolId.wrap(
            keccak256(abi.encode("nonexistent perp id"))
        );
        vm.assume(PoolId.unwrap(nonexistentPerpId) != PoolId.unwrap(perpId));

        vm.expectRevert(IPerpManager.PerpDoesNotExist.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(nonexistentPerpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_FullMulDivFailed_ZeroMarginRatio(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        params.marginRatio = 0;

        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_NoLiquidityToReceiveFees_MakerRangeBelowPrice(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams
            memory makerParams = genOpenMakerParams(perpId, openMakerInputs);
        (, int24 tick, , ) = slot0(perpId);
        vm.assume(makerParams.tickUpper <= tick);

        mintAndApprove(openMakerInputs.caller, makerParams.margin);
        vm.prank(openMakerInputs.caller);
        uint256 makerPosId = perpManager.openMakerPos(perpId, makerParams);
        IPerpManager.Position memory makerPos = pos(makerPosId);

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        vm.expectRevert(Pool.NoLiquidityToReceiveFees.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_NoLiquidityToReceiveFees_MakerRangeAbovePrice(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams
            memory makerParams = genOpenMakerParams(perpId, openMakerInputs);
        (, int24 tick, , ) = slot0(perpId);
        vm.assume(makerParams.tickLower > tick);

        mintAndApprove(openMakerInputs.caller, makerParams.margin);
        vm.prank(openMakerInputs.caller);
        uint256 makerPosId = perpManager.openMakerPos(perpId, makerParams);
        IPerpManager.Position memory makerPos = pos(makerPosId);

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        vm.expectRevert(Pool.NoLiquidityToReceiveFees.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_MinimumAmountInsufficient(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        openTakerInputs.isLong = true;
        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        (, int256 perpDelta, ) = perpManager.quoteOpenTakerPosition(
            perpId,
            params
        );
        params.unspecifiedAmountLimit = perpDelta.abs().toUint128() + 1;

        vm.expectRevert(UniV4Router.MinimumAmountInsufficient.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_MaximumAmountExceeded(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        openTakerInputs.isLong = false;
        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        (, int256 perpDelta, ) = perpManager.quoteOpenTakerPosition(
            perpId,
            params
        );
        params.unspecifiedAmountLimit = perpDelta.abs().toUint128() - 1;

        vm.expectRevert(UniV4Router.MaximumAmountExceeded.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_CouldNotFullyFill(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);

        uint256 newNotional = maxTakerNotional(
            perpId,
            makerPos,
            openTakerInputs.isLong
        ) + 0.00001e6; // 0.00001 USDC
        uint256 newMargin = newNotional.fullMulDivUp(
            params.marginRatio,
            SCALE_1E6
        );
        params.margin = newMargin > type(uint128).max
            ? type(uint128).max
            : newMargin.toUint128();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(
            config(perpId)
        );
        uint24 protocolFee = perpManager.protocolFee();

        uint256 creatorFeeAmt = newNotional.fullMulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = newNotional.fullMulDiv(
            insuranceFee,
            SCALE_1E6
        );
        uint256 lpFeeAmt = newNotional.fullMulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = newNotional.fullMulDiv(protocolFee, SCALE_1E6);

        totalFees = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt;
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        vm.expectRevert(IPerpManager.CouldNotFullyFill.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_0x11_NotionalOverflow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);

        uint256 newNotional = type(uint128).max;
        uint256 newMargin = newNotional.fullMulDivUp(
            params.marginRatio,
            SCALE_1E6
        );
        params.margin = newMargin > type(uint128).max
            ? type(uint128).max
            : newMargin.toUint128();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(
            config(perpId)
        );
        uint24 protocolFee = perpManager.protocolFee();

        uint256 creatorFeeAmt = newNotional.fullMulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = newNotional.fullMulDiv(
            insuranceFee,
            SCALE_1E6
        );
        uint256 lpFeeAmt = newNotional.fullMulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = newNotional.fullMulDiv(protocolFee, SCALE_1E6);

        totalFees = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt;
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        vm.expectRevert("panic: arithmetic underflow or overflow (0x11)");
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_TransferFromFailed(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);

        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);
        uint256 allowance = vm.randomUint(0, params.margin + totalFees - 1);
        vm.prank(openTakerInputs.caller);
        usdc.approve(address(perpManager), allowance);

        vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_InvalidMargin(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        params.margin = bound(params.margin, 0, MIN_OPENING_MARGIN - 1)
            .toUint128();

        vm.expectRevert(IPerpManager.InvalidMargin.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_InvalidMarginRatio_TooLow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);

        uint256 maxNotional = maxTakerNotional(
            perpId,
            makerPos,
            openTakerInputs.isLong
        );
        uint256 minMarginRatio = MIN_OPENING_MARGIN.fullMulDivUp(
            SCALE_1E6,
            maxNotional
        );
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios)
            .marginRatios(config(perpId), false);

        vm.assume(minMarginRatio < mrs.min);
        params.marginRatio = bound(
            params.marginRatio,
            minMarginRatio,
            mrs.min - 1
        ).toUint24();

        uint256 minNotional = MIN_OPENING_MARGIN.fullMulDivUp(
            SCALE_1E6,
            params.marginRatio
        );
        uint256 newNotional = bound(
            openTakerInputs.notional,
            minNotional,
            maxNotional
        );
        params.margin = newNotional
            .fullMulDiv(params.marginRatio, SCALE_1E6)
            .toUint128();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(
            config(perpId)
        );
        uint24 protocolFee = perpManager.protocolFee();

        uint256 creatorFeeAmt = newNotional.mulDiv(creatorFee, SCALE_1E6);
        uint256 insuranceFeeAmt = newNotional.mulDiv(insuranceFee, SCALE_1E6);
        uint256 lpFeeAmt = newNotional.mulDiv(lpFee, SCALE_1E6);
        uint256 protocolFeeAmt = newNotional.mulDiv(protocolFee, SCALE_1E6);

        totalFees = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt;
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }

    function testFuzz_OpenTakerPosition_Reverts_InvalidMarginRatio_TooHigh(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position
            memory makerPos = openMakerPositionAroundCurrentPrice(
                openMakerInputs,
                perpId
            );

        (
            IPerpManager.OpenTakerPositionParams memory params,
            uint256 totalFees
        ) = genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, params.margin + totalFees);

        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios)
            .marginRatios(config(perpId), false);
        params.marginRatio = bound(
            params.marginRatio,
            mrs.max + 1,
            type(uint24).max
        ).toUint24();

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, params);
    }
}
