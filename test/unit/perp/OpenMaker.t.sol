// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { MAX_TICK, MIN_OPENING_MARGIN, MIN_TICK, Q192, Q96, TICK_SPACING, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    Capacity,
    Cumulatives,
    FundingState,
    Maker,
    MakerFunding,
    OpenMakerParams,
    PhysicalCapacity,
    Position
} from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";
import { PerpMock } from "../../mocks/PerpMock.sol";

contract OpenMakerTest is Base {
    using SafeTransferLib for address;

    function setUp() public override {
        super.setUp();
        upgradeToPerpMock(perp);
    }

    // Reverts

    function test_openMaker_Reverts_DeadlineExpired() public {
        OpenMakerParams memory params = maker1Params();
        params.deadline = 0;
        expectRevert_DeadlineExpired(users.maker1, abi.encodeCall(perp.openMaker, (params)));
    }

    function test_openMaker_Reverts_MarginTooHigh() public {
        OpenMakerParams memory params = maker1Params();
        params.margin = uint128(type(int128).max) + 1;

        expectRevert_MarginTooHigh(users.maker1, abi.encodeCall(perp.openMaker, (params)));
    }

    function test_openMaker_Reverts_ZeroAddress() public {
        OpenMakerParams memory params = maker1Params();
        params.holder = address(0);
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    // Valid entry guards: opening margin -> tick bounds -> nonzero liquidity.
    function test_openMaker_Reverts_MarginTooLow() public {
        OpenMakerParams memory params = maker1Params();
        params.margin = MIN_OPENING_MARGIN - 1;

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_TicksOutOfBounds_Lower() public {
        OpenMakerParams memory params = maker1Params();
        params.tickLower = MIN_TICK - TICK_SPACING;

        vm.expectRevert(Errors.TicksOutOfBounds.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_TicksOutOfBounds_Upper() public {
        OpenMakerParams memory params = maker1Params();
        params.tickUpper = MAX_TICK + TICK_SPACING;

        vm.expectRevert(Errors.TicksOutOfBounds.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_ZeroLiquidity() public {
        OpenMakerParams memory params = maker1Params();
        params.liquidity = 0;

        vm.expectRevert(Errors.ZeroLiquidity.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    // Valid pool modification: each input limit -> whole-atom capacity -> initial health.
    function test_openMaker_Reverts_MaxAmtExceeded_PerpLimitOnly() public {
        OpenMakerParams memory params = maker1Params();
        params.maxAmt0In = 0;

        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_ZeroCapacity() public {
        // narrow range straddling the current tick (39122) with dust liquidity: both capacity sides floor to zero
        OpenMakerParams memory params = maker1Params();
        params.tickLower = 39_090;
        params.tickUpper = 39_150;
        params.liquidity = 1000;

        vm.expectRevert(Errors.ZeroCapacity.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_MarginRatioTooLow() public {
        OpenMakerParams memory params = maker1Params();
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint256 initialPrice = INITIAL_INDEX / Q96;
        uint128 lo = 1;
        uint128 hi = 1e9;
        while (lo < hi) {
            uint128 mid = lo + (hi - lo + 1) / 2;
            (uint256 down0, uint256 down1) = principalAmounts(params.tickLower, params.tickUpper, mid, sqrtPrice, false);
            (uint256 up0, uint256 up1) = principalAmounts(params.tickLower, params.tickUpper, mid, sqrtPrice, true);
            // At the initial $50 mark, inventory value exceeds the isolated perp debt.
            uint256 value = down0 * initialPrice + down1;
            uint256 loss = (up0 - down0) * initialPrice + up1 - down1;
            if (value + loss <= params.margin) lo = mid;
            else hi = mid - 1;
        }
        params.liquidity = lo + 1;
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
        params.liquidity = lo;
        uint256 id = openMaker(params);
        assertEq(perp.makerDetails(id).liquidity, lo);
    }

    // Happy paths

    // Every earlier gate passes: stored position, owner/caller flows, and inclusive boundaries.
    function test_openMaker() public {
        OpenMakerParams memory params = maker1Params();
        params.deadline = uint64(block.timestamp);
        (, uint160 sqrtPrice,,) = perp.poolState();
        params.maxAmt0In = SqrtPriceMath.getAmount0Delta(
            sqrtPrice, TickMath.getSqrtPriceAtTick(params.tickUpper), params.liquidity, true
        );
        params.maxAmt1In = SqrtPriceMath.getAmount1Delta(
            TickMath.getSqrtPriceAtTick(params.tickLower), sqrtPrice, params.liquidity, true
        );

        uint256 expectedId = perp.nextPosId();
        Position memory expectedPosition = Position({
            delta: addLiquidityDelta(params.tickLower, params.tickUpper, params.liquidity, sqrtPrice),
            margin: params.margin,
            lastCumlFundingX96: 0
        });
        MakerFunding memory expectedFunding;
        Maker memory expectedMaker = Maker({
            tickLower: params.tickLower,
            tickUpper: params.tickUpper,
            liquidity: params.liquidity,
            lastLpFeeGrowthInsideX128: 0,
            lastCumlFunding: expectedFunding,
            lastFundingCorrectionX128: 0
        });
        uint256 payerBefore = USDC.balanceOf(users.maker2);
        uint256 holderBefore = USDC.balanceOf(users.maker1);
        PhysicalCapacity memory expectedPhysical =
            physicalCapacityX64(params.tickLower, params.tickUpper, params.liquidity, sqrtPrice);
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(expectedPhysical);
        vm.expectEmit(address(perp));
        emit IPerp.CapacityUpdated(Capacity(
                uint128(expectedPhysical.longCloseX64 >> 64), uint128(expectedPhysical.shortCloseX64 >> 64)
            ));
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(int128(params.margin), params.margin);
        vm.expectEmit(address(perp));
        emit IPerp.MakerOpened(
            expectedId,
            params.holder,
            params.tickLower,
            params.tickUpper,
            params.liquidity,
            expectedPosition.delta,
            0,
            expectedFunding
        );
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(expectedId, address(0), params.holder);

        vm.prank(users.maker2);
        uint256 posId = perp.openMaker(params);

        assertEq(posId, expectedId);
        assertEq(perp.nextPosId(), expectedId + 1, "one position id consumed");
        assertEq(abi.encode(perp.positions(posId)), abi.encode(expectedPosition), "complete position");
        assertEq(abi.encode(perp.makerDetails(posId)), abi.encode(expectedMaker), "complete maker checkpoints");
        FundingState memory fundingState = perp.fundingState();
        assertEq(fundingState.baseX96, int256(expectedPosition.delta.amount0()) * int256(Q96));
        assertEq(
            fundingState.inventoryX96,
            int256(uint256(params.liquidity))
                * (int256(Q192 / sqrtPrice) - int256(Q192 / TickMath.getSqrtPriceAtTick(params.tickUpper)))
        );
        assertEq(fundingState.makerLiquidity, params.liquidity);
        PhysicalCapacity memory raw = PerpMock(address(perp)).rawPhysicalCapacity();
        assertEq(abi.encode(raw), abi.encode(expectedPhysical));
        assertEq(perp.positionOwner(posId), users.maker1);
        assertEq(USDC.balanceOf(users.maker2), payerBefore - MAKER_1_MARGIN);
        assertEq(USDC.balanceOf(users.maker1), holderBefore);
        assertEq(USDC.balanceOf(address(perp)), MAKER_1_MARGIN);
        // perp state
        Capacity memory cap = perp.capacity();
        assertEq(cap.long, makerCapacity(perp, expectedMaker).long);
        assertEq(cap.short, makerCapacity(perp, expectedMaker).short);
        assertEq(perp.solvencyState().totalMargin, MAKER_1_MARGIN);
    }

    function test_openMaker_CheckpointsExistingFundingAndLpFees() public {
        openMaker1();
        openTaker1();
        skip(1 hours);
        perp.touch();
        skip(1 hours);
        perp.touch();
        Cumulatives memory cumls = perp.cumulatives();
        assertNotEq(cumls.fundingX96, 0, "nonzero funding history");
        (int24 tick, uint160 sqrtPrice,,) = perp.poolState();
        OpenMakerParams memory params = maker1Params();
        (MakerFunding memory checkpoint, uint256 lpCheckpoint) =
            PerpMock(address(perp)).makerCheckpoints(params.tickLower, params.tickUpper, tick);
        assertGt(lpCheckpoint, 0, "range has previously earned LP fees");
        uint256 expectedId = perp.nextPosId();
        vm.expectEmit(address(perp));
        emit IPerp.MakerOpened(
            expectedId,
            params.holder,
            params.tickLower,
            params.tickUpper,
            params.liquidity,
            addLiquidityDelta(params.tickLower, params.tickUpper, params.liquidity, sqrtPrice),
            cumls.fundingX96,
            checkpoint
        );
        vm.prank(users.maker1);
        uint256 id = perp.openMaker(params);

        Maker memory actual = perp.makerDetails(id);
        assertEq(perp.positions(id).lastCumlFundingX96, cumls.fundingX96);
        assertEq(abi.encode(actual.lastCumlFunding), abi.encode(checkpoint));
        assertEq(actual.lastLpFeeGrowthInsideX128, lpCheckpoint);
        assertEq(actual.lastFundingCorrectionX128, cumls.fundingCorrectionX128);
        assertEq(perp.previewPosition(id).pendingFunding, 0, "new maker owes no past funding");
        assertEq(perp.previewPosition(id).pendingLpFees, 0, "new maker receives no past fees");
    }
}
