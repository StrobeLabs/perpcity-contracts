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

contract BackstopTakerTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public makerPos1Id;
    uint256 public takerPos1Id;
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

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPos1Id = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function test_backstopTaker() public {
        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        uint256 liquidatorBalanceBefore = USDC.balanceOf(LIQUIDATOR);

        // A backstop that moves the NFT to a different recipient still (correctly) clears the token approval.
        vm.prank(TAKER_1_HOLDER);
        perp.approve(keeper, takerPos1Id);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
        vm.stopPrank();

        assertEq(USDC.balanceOf(LIQUIDATOR), liquidatorBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.ownerOf(takerPos1Id), BACKSTOP_RECIPIENT);
        assertEq(perp.getApproved(takerPos1Id), address(0), "real transfer must clear token approval");
    }

    /// rd3-I-03 — when the backstop recipient equals the current owner, the transfer is skipped so the owner's
    /// token-specific keeper approval is preserved. On baseline the unconditional self-transfer clears it.
    function test_backstopTaker_SelfRecipientPreservesTokenApproval() public {
        vm.prank(TAKER_1_HOLDER);
        perp.approve(keeper, takerPos1Id);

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
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, TAKER_1_HOLDER);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(perp.ownerOf(takerPos1Id), TAKER_1_HOLDER, "owner changed on self-recipient backstop");
        assertEq(perp.getApproved(takerPos1Id), keeper, "token approval cleared on self-recipient backstop");
        assertFalse(_hasNftTransfer(logs), "self-recipient backstop emitted an ERC-721 transfer");

        // The preserved approval is still usable: the keeper can adjust the position.
        int128 marginDelta = 1e6;
        deal(USDC, keeper, uint128(marginDelta));
        vm.startPrank(keeper);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustTaker(AdjustTakerParams({posId: takerPos1Id, marginDelta: marginDelta, perpDelta: 0, amt1Limit: 0}));
        vm.stopPrank();
    }

    function _hasNftTransfer(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == TRANSFER_TOPIC) return true;
        }
        return false;
    }

    function test_backstopTaker_Reverts_NonTakerPosition() public {
        vm.expectRevert(NonTakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(PositionDoesNotExist.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id + 1, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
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
        vm.expectRevert(MarginRatioTooLow.selector);
        perp.backstopTaker(takerPos1Id, insufficentMargin, BACKSTOP_RECIPIENT);
        vm.stopPrank();
    }
}
