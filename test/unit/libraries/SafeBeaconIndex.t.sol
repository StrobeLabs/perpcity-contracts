// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {SafeBeaconIndex} from "../../../src/libraries/SafeBeaconIndex.sol";
import {ConfigurableBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import {MAX_INDEX_X96, MIN_INDEX_X96, Q96} from "../../../src/libraries/Constants.sol";
import {BeaconIndexUnreadable, PriceOutsideRange, StaleBeaconIndex} from "../../../src/libraries/Errors.sol";

/// @dev Exposes `SafeBeaconIndex.read` so missing, stale, and out-of-range observations can be
/// exercised without standing up a market.
contract SafeBeaconIndexHarness {
    function read(IBeacon beacon, uint256 latency) external view returns (uint128) {
        return SafeBeaconIndex.read(beacon, latency);
    }
}

contract SafeBeaconIndexTest is Base {
    uint256 internal constant VALID_INDEX = 50 * Q96;

    SafeBeaconIndexHarness internal harness;
    ConfigurableBeacon internal beacon;

    function setUp() public override {
        super.setUp();
        // Warp past the fixture latency so `block.timestamp - LATENCY` cannot underflow.
        vm.warp(LATENCY + 1 days);
        harness = new SafeBeaconIndexHarness();
        beacon = new ConfigurableBeacon(0, 0);
    }

    function test_read_RevertsWhenIndexFunctionMissing() public {
        NoIndexBeacon missing = new NoIndexBeacon();
        vm.expectRevert(BeaconIndexUnreadable.selector);
        harness.read(IBeacon(address(missing)), LATENCY);
    }

    function test_read_RevertsWhenIndexReverts() public {
        beacon.setFail(true);
        vm.expectRevert(BeaconIndexUnreadable.selector);
        _read();
    }

    function test_read_RevertsWhenAgeIsLatencyPlusOne() public {
        beacon.set(VALID_INDEX, block.timestamp - LATENCY - 1);
        vm.expectRevert(StaleBeaconIndex.selector);
        _read();
    }

    function test_read_RevertsWhenUpdatedAtIsZero() public {
        beacon.set(VALID_INDEX, 0);
        vm.expectRevert(StaleBeaconIndex.selector);
        _read();
    }

    function test_read_RevertsWhenUpdatedAtIsInTheFuture() public {
        beacon.set(VALID_INDEX, block.timestamp + 1);
        vm.expectRevert(StaleBeaconIndex.selector);
        _read();
    }

    function test_read_RevertsWhenUpdatedAtIsUint256Max() public {
        beacon.set(VALID_INDEX, type(uint256).max);
        vm.expectRevert(StaleBeaconIndex.selector);
        _read();
    }

    function test_read_RevertsWhenAgeExceedsCustomLatency() public {
        uint256 custom = 1 hours;
        beacon.set(VALID_INDEX, block.timestamp - custom - 1);
        vm.expectRevert(StaleBeaconIndex.selector);
        harness.read(IBeacon(address(beacon)), custom);
    }

    function test_read_RevertsWhenIndexIsOneBelowMin() public {
        beacon.set(MIN_INDEX_X96 - 1, block.timestamp);
        vm.expectRevert(PriceOutsideRange.selector);
        _read();
    }

    function test_read_RevertsWhenIndexIsZero() public {
        beacon.set(0, block.timestamp);
        vm.expectRevert(PriceOutsideRange.selector);
        _read();
    }

    function test_read_RevertsWhenIndexIsOneAboveMax() public {
        beacon.set(MAX_INDEX_X96 + 1, block.timestamp);
        vm.expectRevert(PriceOutsideRange.selector);
        _read();
    }

    function test_read_RevertsWhenIndexIsUint256Max() public {
        beacon.set(type(uint256).max, block.timestamp);
        vm.expectRevert(PriceOutsideRange.selector);
        _read();
    }

    function test_read_AcceptsUpdatedAtEqualToBlockTimestamp() public {
        beacon.set(VALID_INDEX, block.timestamp);
        assertEq(_read(), uint128(VALID_INDEX), "age 0 is fresh");
    }

    function test_read_AcceptsUpdatedAtEqualToLatency() public {
        beacon.set(VALID_INDEX, block.timestamp - LATENCY);
        assertEq(_read(), uint128(VALID_INDEX), "age == LATENCY is still fresh");
    }

    function test_read_AcceptsAgeEqualToCustomLatency() public {
        uint256 custom = 1 hours;
        beacon.set(VALID_INDEX, block.timestamp - custom);
        assertEq(harness.read(IBeacon(address(beacon)), custom), uint128(VALID_INDEX));
    }

    function test_read_AcceptsMinIndex() public {
        beacon.set(MIN_INDEX_X96, block.timestamp);
        assertEq(_read(), uint128(MIN_INDEX_X96), "min index is inclusive");
    }

    function test_read_AcceptsMaxIndex() public {
        beacon.set(MAX_INDEX_X96, block.timestamp);
        assertEq(_read(), uint128(MAX_INDEX_X96), "max index is inclusive");
    }

    function test_read_AcceptsInteriorIndexAndAge() public {
        beacon.set(VALID_INDEX, block.timestamp - LATENCY / 2);
        assertEq(_read(), uint128(VALID_INDEX));
    }

    function _read() internal view returns (uint128) {
        return harness.read(IBeacon(address(beacon)), LATENCY);
    }
}
