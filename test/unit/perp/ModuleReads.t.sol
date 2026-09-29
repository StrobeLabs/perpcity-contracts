// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

/// @dev moduleReads must share previewAccrue's time-advanced EMAs and mark with previewPosition.
contract ModuleReadsTest is Base {
    using SafeTransferLib for address;

    Perp public perp;
    uint256 public takerPosId;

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
        perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        perp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    /// @dev Same-block (dt == 0) marks already agreed before the fix; keep that invariant.
    function test_moduleReads_MarkMatchesPreview_WhenDtZero() public view {
        assertEq(perp.moduleReads().markPrice, perp.previewPosition(takerPosId).markPrice);
    }

    /// @dev After idle time with a moved index, stored EMAs are stale. moduleReads must use the accrued snapshot
    /// so its mark matches previewPosition (and would disagree if it still priced off s.emas).
    function test_moduleReads_MarkMatchesPreview_AfterIdleEmaAdvance() public {
        assertEq(
            perp.moduleReads().markPrice,
            perp.previewPosition(takerPosId).markPrice,
            "pre-warp marks must already agree"
        );

        updateBeacon(INITIAL_INDEX * 21 / 20);
        skip(1 days);

        ModuleReads memory reads = perp.moduleReads();
        PositionPreview memory pv = perp.previewPosition(takerPosId);

        assertEq(reads.markPrice, pv.markPrice, "accrued mark must match previewPosition after idle EMA advance");
        assertEq(reads.beaconIndex, INITIAL_INDEX * 21 / 20);
        (, uint256 updatedAt) = modules.beacon.index();
        assertEq(reads.beaconUpdatedAt, updatedAt);
        // Production Pricing folds EMA premium into the mark; a day of idle with a moved index must move the mark
        // off the pre-warp value so this case actually exercises accrued EMAs.
        assertTrue(reads.markPrice != INITIAL_INDEX, "idle accrual should reprice the mark off the opening index");
    }
}
