// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Errors } from "src/libraries/Errors.sol";

import { Base } from "../../Base.sol";
import { ConfigurableBeacon } from "../../mocks/Beacon.sol";

contract BeaconIndexTest is Base {
    ConfigurableBeacon internal beacon;

    function setUp() public override {
        super.setUp();
        // Fixture LATENCY is 24h; warp past it so `block.timestamp - LATENCY` cannot underflow.
        vm.warp(LATENCY + 1 days);

        beacon = _installConfigurableBeacon(INITIAL_INDEX, block.timestamp);
        vm.label(address(beacon), "configurableBeacon");

        openMaker1();
        openTaker1();
    }

    // Reverts

    /// @dev Every entry point that accrues reads the beacon first, so an unreadable index blocks them all.
    function test_accrue_Reverts_BeaconIndexUnreadable() public {
        beacon.setFail(true);
        _assertWritePathsRevert(Errors.BeaconIndexUnreadable.selector);
    }

    // Helpers

    function _installConfigurableBeacon(
        uint256 index,
        uint256 updatedAt
    )
        internal
        returns (ConfigurableBeacon installed)
    {
        installed = new ConfigurableBeacon(index, updatedAt);
        vm.prank(address(governor));
        perp.setBeacon(installed);
    }

    /// @dev Calls every accruing entry point as the user allowed to make it and expects each to revert with `err`.
    function _assertWritePathsRevert(bytes4 err) internal {
        vm.expectRevert(err);
        perp.touch();

        vm.prank(users.maker1);
        vm.expectRevert(err);
        perp.openMaker(maker1Params());

        vm.prank(users.taker1);
        vm.expectRevert(err);
        perp.openTaker(taker1Params());

        vm.prank(users.maker1);
        vm.expectRevert(err);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));

        vm.prank(users.maker1);
        vm.expectRevert(err);
        perp.moveMaker(moveMakerParams(posIds.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY, 0));

        vm.prank(users.taker1);
        vm.expectRevert(err);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 0));

        vm.startPrank(users.liquidator);
        vm.expectRevert(err);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, 1);
        vm.expectRevert(err);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, 1);
        vm.stopPrank();

        vm.startPrank(users.backstopper);
        vm.expectRevert(err);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.expectRevert(err);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.stopPrank();

        vm.startPrank(address(governor));
        vm.expectRevert(err);
        perp.setFeesModule(modules.fees);
        vm.expectRevert(err);
        perp.setFundingModule(modules.funding);
        vm.expectRevert(err);
        perp.setMarginRatiosModule(modules.marginRatios);
        vm.expectRevert(err);
        perp.setPriceImpactModule(modules.priceImpact);
        vm.expectRevert(err);
        perp.setPricingModule(modules.pricing);
        vm.stopPrank();

        vm.prank(users.perpOwner);
        vm.expectRevert(err);
        perp.setEmaWindow(EMA_WINDOW);
    }
}
