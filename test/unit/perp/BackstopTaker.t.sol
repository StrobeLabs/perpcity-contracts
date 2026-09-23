// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";
import {Vm} from "forge-std/Vm.sol";

contract BackstopTakerTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    Perp public perp;
    uint256 public makerPos1Id;
    uint256 public takerPos1Id;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPos1Id = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPos1Id = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function test_backstopTaker() public {
        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        uint256 liquidatorBalanceBefore = USDC.balanceOf(LIQUIDATOR);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();

        assertEq(USDC.balanceOf(LIQUIDATOR), liquidatorBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.positionOwner(takerPos1Id), BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_SelfRecipientPreservesOwnership() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.recordLogs();
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, TAKER_1_HOLDER, EXPIRE_AFTER);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(perp.positionOwner(takerPos1Id), TAKER_1_HOLDER, "owner changed on self-recipient backstop");
        assertFalse(_hasOwnerUpdate(logs), "self-recipient backstop emitted an ownership update");

        // the unchanged owner can still adjust the position
        int128 marginDelta = 1e6;
        deal(USDC, TAKER_1_HOLDER, uint128(marginDelta));
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPos1Id,
                marginDelta: marginDelta,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    /// @dev Characterizes the backstop/liquidation threshold asymmetry: the post-backstop gate
    /// requires full equity >= liqMarginRatio * value, while liquidation eligibility subtracts the
    /// prospective liquidation fee from equity first. A backstop restoring health anywhere inside
    /// [liqMr * val, liqMr * val + liqFee) is accepted yet immediately liquidatable in the next
    /// transaction. The window scales with the liquidation fee; a high-fee perp makes it wide
    /// enough to demonstrate deterministically with a modest backstop.
    function test_backstopTaker_MinimumBackstopCanBeImmediatelyLiquidatable() public {
        Modules memory highLiqFeeModules = modules;
        highLiqFeeModules.fees = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 1e6);
        Perp highLiqFeePerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                highLiqFeeModules,
                EMA_WINDOW,
                LATENCY,
                bytes32("backstop"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), MAKER_1_MARGIN);
        highLiqFeePerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), TAKER_1_MARGIN);
        uint256 takerPosId = highLiqFeePerp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 17 / 20);
        highLiqFeePerp.touch();

        skip(1 hours);
        highLiqFeePerp.touch();

        skip(4 days); // funding drains the long below the backstop ratio
        highLiqFeePerp.touch();

        // the backstop passes both gates (below backstop ratio before, above liq ratio after)...
        uint128 marginIn = 10e6;
        deal(USDC, LIQUIDATOR, marginIn);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(highLiqFeePerp), marginIn);
        highLiqFeePerp.backstopTaker(takerPosId, marginIn, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();
        assertEq(highLiqFeePerp.positionOwner(takerPosId), BACKSTOP_RECIPIENT);

        // ...yet the received position is liquidatable in the very next transaction, because the
        // eligibility check subtracts the liquidation fee the backstop gate ignored
        uint128 perpAmount = int256(highLiqFeePerp.positions(takerPosId).delta.amount0()).abs().toUint128();
        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);

        assertEq(highLiqFeePerp.positionOwner(takerPosId), address(0), "full liquidation clears ownership");
    }

    function test_backstopTaker_Reverts_DeadlineExpired() public {
        vm.expectRevert(Errors.DeadlineExpired.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, 0);
        assertEq(perp.positionOwner(takerPos1Id), TAKER_1_HOLDER);
    }

    function test_backstopTaker_DeadlineEqualsBlockTimestamp() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, uint64(block.timestamp));
        vm.stopPrank();

        assertEq(perp.positionOwner(takerPos1Id), BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_Reverts_NonTakerPosition() public {
        vm.expectRevert(Errors.NonTakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id + 1, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_ZeroAddress() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, address(0), EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_MarginTooHigh() public {
        vm.expectRevert(Errors.MarginTooHigh.selector);
        perp.backstopTaker(takerPos1Id, uint128(type(int128).max) + 1, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
    }

    function test_backstopTaker_Reverts_MarginRatioTooLow() public {
        uint128 insufficentMargin = 1e6;
        deal(USDC, LIQUIDATOR, insufficentMargin);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), insufficentMargin);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.backstopTaker(takerPos1Id, insufficentMargin, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();
    }

    function _hasOwnerUpdate(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == IPerp.PositionOwnerUpdated.selector) {
                return true;
            }
        }
        return false;
    }
}
