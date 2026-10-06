// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Perp} from "src/Perp.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

contract BatchTest is Base {
    using SafeTransferLib for address;

    Perp public perp;
    bytes[] internal calls;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function test_batch_Reverts_FunctionDoesNotExist() public {
        calls.push(abi.encodeWithSignature("nonExistentFunction()"));

        vm.expectRevert(bytes(""));
        perp.batch(calls);
    }

    function test_batch_Reverts_WithETHValue() public {
        vm.deal(address(this), 1);

        // An empty batch isolates the non-payable check on batch itself.
        (bool success,) = address(perp).call{value: 1}(abi.encodeCall(perp.batch, (calls)));
        assertFalse(success);
    }

    function test_batch_Reverts_WhenViewCallReverts() public {
        calls.push(abi.encodeCall(perp.previewPosition, (1)));

        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.batch(calls);
    }

    function test_batch_ReturnsViewResults() public {
        calls.push(abi.encodeCall(perp.nextPosId, ()));
        calls.push(abi.encodeCall(perp.owner, ()));

        bytes[] memory results = perp.batch(calls);

        assertEq(results.length, 2);
        assertEq(abi.decode(results[0], (uint256)), 1);
        assertEq(abi.decode(results[1], (address)), PERP_OWNER);
    }

    function test_batch_Reverts_WhenStateChangingCallReverts() public {
        calls.push(abi.encodeCall(perp.touch, ()));
        calls.push(abi.encodeCall(perp.setLatency, (1)));

        // The owner check sees the batch caller, who is not the owner.
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.batch(calls);
    }

    function test_batch_OpensAndAdjustsMakerAsCaller() public {
        uint256 posId = perp.nextPosId();
        int128 marginDelta = 50e6;
        uint128 totalMargin = MAKER_1_MARGIN + uint128(marginDelta);

        calls.push(abi.encodeCall(perp.openMaker, (maker1Params)));
        calls.push(abi.encodeCall(perp.adjustMaker, (adjustParams(posId, marginDelta, 0))));

        deal(USDC, MAKER_1_HOLDER, totalMargin);
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), totalMargin);
        bytes[] memory results = perp.batch(calls);
        vm.stopPrank();

        // adjustMaker passes the owner check only if it runs as the batch caller.
        assertEq(results.length, 2);
        assertEq(abi.decode(results[0], (uint256)), posId);
        assertEq(results[1].length, 0);
        assertEq(perp.positionOwner(posId), MAKER_1_HOLDER);
        assertEq(perp.positions(posId).margin, totalMargin);
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), 0);
    }

    /* MAKER REBALANCING */

    function test_batch_AdjustsMultipleMakers() public {
        uint256 posId1 = openMakerFor(MAKER_1_HOLDER, maker1Params);
        uint256 posId2 = openMakerFor(MAKER_1_HOLDER, maker2Params);
        int128 marginDelta = 10e6;
        int128 liquidityDelta = 1e6;

        calls.push(abi.encodeCall(perp.adjustMaker, (adjustParams(posId1, marginDelta, liquidityDelta))));
        calls.push(abi.encodeCall(perp.adjustMaker, (adjustParams(posId2, marginDelta, liquidityDelta))));
        // A read after the writes sees their effects.
        calls.push(abi.encodeCall(perp.makerDetails, (posId2)));

        deal(USDC, MAKER_1_HOLDER, 2 * uint128(marginDelta));
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 2 * uint128(marginDelta));
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(posId1, MAKER_1_HOLDER, marginDelta, liquidityDelta, 0, 0, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(posId2, MAKER_1_HOLDER, marginDelta, liquidityDelta, 0, 0, 0, 0);
        bytes[] memory results = perp.batch(calls);
        vm.stopPrank();

        assertEq(results[0].length, 0);
        assertEq(results[1].length, 0);
        assertEq(abi.decode(results[2], (Maker)).liquidity, MAKER_2_LIQUIDITY + uint128(liquidityDelta));
        assertEq(perp.makerDetails(posId1).liquidity, MAKER_1_LIQUIDITY + uint128(liquidityDelta));
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), 0);
    }

    function test_batch_Reverts_WhenOneMakerAdjustmentReverts() public {
        uint256 posId1 = openMakerFor(MAKER_1_HOLDER, maker2Params);
        uint256 posId2 = openMakerFor(MAKER_1_HOLDER, maker1Params);

        calls.push(abi.encodeCall(perp.adjustMaker, (adjustParams(posId1, 0, 1e6))));
        // Dust liquidity whose capacity increment floors to zero.
        calls.push(abi.encodeCall(perp.adjustMaker, (adjustParams(posId2, 0, 300))));

        vm.expectRevert(Errors.ZeroCapacity.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.batch(calls);

        // The first adjustment is rolled back with the rest of the batch.
        assertEq(perp.makerDetails(posId1).liquidity, MAKER_2_LIQUIDITY);
    }

    function test_batch_ExitsFlattensAndReopensMaker() public {
        // A second maker absorbs the rounding dust the exit leaves.
        openMakerFor(MAKER_2_HOLDER, maker2Params);
        uint256 oldPosId = openMakerFor(MAKER_1_HOLDER, maker1Params);

        int128 released = int128(MAKER_1_MARGIN - MIN_OPENING_MARGIN);
        AdjustMakerParams memory exit = adjustParams(oldPosId, -released, -int128(MAKER_1_LIQUIDITY));

        // Size the flatten by simulating the exit, as a client would before sending the batch.
        uint256 snapshot = vm.snapshotState();
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(exit);
        int128 dust = perp.positions(oldPosId).delta.amount0();
        vm.revertToState(snapshot);
        assertLt(dust, 0, "exit leaves a dust short");

        AdjustTakerParams memory flatten = AdjustTakerParams({
            posId: oldPosId,
            marginDelta: 0,
            perpDelta: -int256(dust),
            amt1Limit: type(uint256).max,
            maxTotalFee: type(uint256).max,
            reduceOnly: true,
            deadline: EXPIRE_AFTER
        });

        // Reopen a shifted range funded by the margin the exit releases.
        OpenMakerParams memory reopen = maker1Params;
        reopen.margin = uint128(released);
        reopen.tickLower = 39000;
        reopen.tickUpper = 39840;
        reopen.liquidity = MAKER_1_LIQUIDITY / 2;

        calls.push(abi.encodeCall(perp.adjustMaker, (exit)));
        calls.push(abi.encodeCall(perp.adjustTaker, (flatten)));
        calls.push(abi.encodeCall(perp.openMaker, (reopen)));

        uint256 newPosId = perp.nextPosId();
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), reopen.margin);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(oldPosId, MAKER_1_HOLDER, address(0));
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(newPosId, address(0), MAKER_1_HOLDER);
        bytes[] memory results = perp.batch(calls);
        vm.stopPrank();

        assertEq(abi.decode(results[2], (uint256)), newPosId);
        assertEq(perp.positionOwner(oldPosId), address(0));
        assertEq(perp.positionOwner(newPosId), MAKER_1_HOLDER);
        assertEq(perp.makerDetails(newPosId).liquidity, reopen.liquidity);
    }

    function openMakerFor(address holder, OpenMakerParams memory params) internal returns (uint256 posId) {
        params.holder = holder;
        deal(USDC, holder, params.margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), params.margin);
        posId = perp.openMaker(params);
        vm.stopPrank();
    }

    /// @dev Adding liquidity takes max amounts in; removing takes min amounts out.
    function adjustParams(uint256 posId, int128 marginDelta, int128 liquidityDelta)
        internal
        pure
        returns (AdjustMakerParams memory)
    {
        uint256 amtLimit = liquidityDelta > 0 ? type(uint256).max : 0;
        return AdjustMakerParams({
            posId: posId,
            marginDelta: marginDelta,
            liquidityDelta: liquidityDelta,
            amt0Limit: amtLimit,
            amt1Limit: amtLimit,
            deadline: EXPIRE_AFTER
        });
    }
}
