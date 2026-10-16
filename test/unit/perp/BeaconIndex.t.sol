// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../Base.sol";
import {ConfigurableBeacon, FixedBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";

contract BeaconIndexTest is Base {
    ConfigurableBeacon internal beacon;

    function setUp() public override {
        super.setUp();
        // Fixture LATENCY is 24h; warp past it so `block.timestamp - LATENCY` cannot underflow.
        vm.warp(LATENCY + 1 days);

        perp = createPerp(modules);
        beacon = _installConfigurableBeacon(INITIAL_INDEX, block.timestamp);

        openMaker1();
        openTaker1();
    }

    function test_staleIndex_RevertsOnMarketCallers() public {
        beacon.set(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        _assertWritePathsRevert(Errors.StaleBeaconIndex.selector);
    }

    function test_futureIndex_RevertsOnMarketCallers() public {
        beacon.set(INITIAL_INDEX, block.timestamp + 1);
        _assertWritePathsRevert(Errors.StaleBeaconIndex.selector);
    }

    function test_unreadableIndex_RevertsOnMarketCallers() public {
        beacon.setFail(true);
        _assertWritePathsRevert(Errors.BeaconIndexUnreadable.selector);
    }

    function test_outOfRangeIndex_RevertsOnMarketCallers() public {
        beacon.set(MIN_INDEX_X96 - 1, block.timestamp);
        _assertWritePathsRevert(Errors.PriceOutsideRange.selector);
    }

    function test_setBeacon_Reverts_IncomingStale() public {
        IBeacon before = perp.modules().beacon;
        ConfigurableBeacon incoming = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp - LATENCY - 1);

        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perp.setBeacon(incoming);

        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(before));
    }

    function test_setBeacon_Reverts_IncomingFutureTimestamp() public {
        IBeacon before = perp.modules().beacon;
        ConfigurableBeacon incoming = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp + 1);

        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perp.setBeacon(incoming);

        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(before));
    }

    function test_setBeacon_Reverts_IncomingNoIndexAbi() public {
        IBeacon before = perp.modules().beacon;
        IBeacon incoming = IBeacon(address(new NoIndexBeacon()));

        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        perp.setBeacon(incoming);

        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(before));
    }

    function test_setBeacon_OutgoingStale_UsesRecovery() public {
        beacon.set(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        IBeacon incoming = new FixedBeacon(75 * Q96);

        vm.expectEmit(true, true, false, false, address(perp));
        emit IPerp.BeaconRecoveryUsed(address(beacon), address(incoming));
        vm.prank(address(marketGovernor));
        perp.setBeacon(incoming);

        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(incoming));
    }

    function test_setBeacon_OutgoingFutureTimestamp_UsesRecovery() public {
        beacon.set(INITIAL_INDEX, block.timestamp + 1);
        IBeacon incoming = new FixedBeacon(75 * Q96);

        vm.expectEmit(true, true, false, false, address(perp));
        emit IPerp.BeaconRecoveryUsed(address(beacon), address(incoming));
        vm.prank(address(marketGovernor));
        perp.setBeacon(incoming);

        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(incoming));
    }

    function _installConfigurableBeacon(uint256 index, uint256 updatedAt)
        internal
        returns (ConfigurableBeacon installed)
    {
        installed = new ConfigurableBeacon(index, updatedAt);
        vm.prank(address(marketGovernor));
        perp.setBeacon(installed);
    }

    function _assertWritePathsRevert(bytes4 err) internal {
        vm.expectRevert(err);
        perp.touch();

        vm.expectRevert(err);
        perp.openMaker(maker1Params());

        vm.expectRevert(err);
        perp.openTaker(taker1Params());

        vm.prank(users.maker1);
        vm.expectRevert(err);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));

        vm.prank(users.taker1);
        vm.expectRevert(err);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 0));

        vm.expectRevert(err);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, 1);

        vm.expectRevert(err);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, 1);

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.startPrank(users.backstopper);
        vm.expectRevert(err);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.expectRevert(err);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.stopPrank();
    }
}
