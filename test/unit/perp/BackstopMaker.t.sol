// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {Vm} from "forge-std/Vm.sol";

contract BackstopMakerTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public makerPos1Id;
    address internal keeper = makeAddr("KEEPER");
    bytes32 internal constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPos1Id = perp.openMaker(maker1Params);
        vm.stopPrank();
    }

    function test_backstopMaker() public {
        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        uint256 liquidatorBalanceBefore = USDC.balanceOf(LIQUIDATOR);

        // A backstop that moves the NFT to a different recipient still (correctly) clears the token approval.
        vm.prank(MAKER_1_HOLDER);
        perp.approve(keeper, makerPos1Id);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
        vm.stopPrank();

        assertEq(USDC.balanceOf(LIQUIDATOR), liquidatorBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.ownerOf(makerPos1Id), BACKSTOP_RECIPIENT);
        assertEq(perp.getApproved(makerPos1Id), address(0), "real transfer must clear token approval");
    }

    /// rd3-I-03 — when the backstop recipient equals the current owner, the transfer is skipped so the owner's
    /// token-specific keeper approval is preserved. On baseline the unconditional self-transfer clears it.
    function test_backstopMaker_SelfRecipientPreservesTokenApproval() public {
        vm.prank(MAKER_1_HOLDER);
        perp.approve(keeper, makerPos1Id);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.recordLogs();
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, MAKER_1_HOLDER);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(perp.ownerOf(makerPos1Id), MAKER_1_HOLDER, "owner changed on self-recipient backstop");
        assertEq(perp.getApproved(makerPos1Id), keeper, "token approval cleared on self-recipient backstop");
        assertFalse(_hasNftTransfer(logs), "self-recipient backstop emitted an ERC-721 transfer");

        // The preserved approval is still usable: the keeper can adjust the position.
        int128 marginDelta = 1e6;
        deal(USDC, keeper, uint128(marginDelta));
        vm.startPrank(keeper);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPos1Id, marginDelta: marginDelta, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0
            })
        );
        vm.stopPrank();
    }

    function _hasNftTransfer(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == TRANSFER_TOPIC) return true;
        }
        return false;
    }

    function test_backstopMaker_Reverts_NonMakerPosition() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        vm.expectRevert(NonMakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(taker1PosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopMaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopMaker_Reverts_MarginRatioTooLow() public {
        uint128 insufficentMargin = 1e6;
        deal(USDC, LIQUIDATOR, insufficentMargin);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), insufficentMargin);
        vm.expectRevert(MarginRatioTooLow.selector);
        perp.backstopMaker(makerPos1Id, insufficentMargin, BACKSTOP_RECIPIENT);
        vm.stopPrank();
    }
}
