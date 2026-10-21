// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Defaults} from "../../utils/Defaults.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {SafeBeaconIndex} from "src/libraries/SafeBeaconIndex.sol";
import {ConfigurableBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import {MAX_INDEX_X96, MIN_INDEX_X96} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";

contract SafeBeaconIndexTest is Defaults {
    ConfigurableBeacon internal beacon;

    function setUp() public {
        // Warp past the fixture latency so `block.timestamp - LATENCY` cannot underflow.
        vm.warp(LATENCY + 1 days);
        beacon = new ConfigurableBeacon(0, 0);
    }

    // Reverts

    function test_read_Reverts_WhenIndexFunctionMissing() public {
        NoIndexBeacon missing = new NoIndexBeacon();
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        this.readBeaconIndex(IBeacon(address(missing)), LATENCY);
    }

    function test_read_Reverts_WhenIndexReverts() public {
        beacon.setFail(true);
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        _read();
    }

    function test_read_Reverts_WhenAgeIsLatencyPlusOne() public {
        beacon.set(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        _read();
    }

    function test_read_Reverts_WhenUpdatedAtIsZero() public {
        beacon.set(INITIAL_INDEX, 0);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        _read();
    }

    function test_read_Reverts_WhenUpdatedAtIsInTheFuture() public {
        beacon.set(INITIAL_INDEX, block.timestamp + 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        _read();
    }

    function test_read_Reverts_WhenUpdatedAtIsUint256Max() public {
        beacon.set(INITIAL_INDEX, type(uint256).max);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        _read();
    }

    function test_read_Reverts_WhenAgeExceedsCustomLatency() public {
        uint256 custom = 1 hours;
        beacon.set(INITIAL_INDEX, block.timestamp - custom - 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        this.readBeaconIndex(IBeacon(address(beacon)), custom);
    }

    function test_read_Reverts_WhenIndexIsOneBelowMin() public {
        beacon.set(MIN_INDEX_X96 - 1, block.timestamp);
        vm.expectRevert(Errors.PriceOutsideRange.selector);
        _read();
    }

    function test_read_Reverts_WhenIndexIsZero() public {
        beacon.set(0, block.timestamp);
        vm.expectRevert(Errors.PriceOutsideRange.selector);
        _read();
    }

    function test_read_Reverts_WhenIndexIsOneAboveMax() public {
        beacon.set(MAX_INDEX_X96 + 1, block.timestamp);
        vm.expectRevert(Errors.PriceOutsideRange.selector);
        _read();
    }

    function test_read_Reverts_WhenIndexIsUint256Max() public {
        beacon.set(type(uint256).max, block.timestamp);
        vm.expectRevert(Errors.PriceOutsideRange.selector);
        _read();
    }

    function test_read_Reverts_SuccessfulCallWithShortReturnData() public {
        uint256[3] memory lengths = [uint256(0), 32, 63];
        for (uint256 i; i < lengths.length; ++i) {
            vm.mockCall(address(beacon), abi.encodeCall(IBeacon.index, ()), new bytes(lengths[i]));
            vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
            _read();
            vm.clearMockedCalls();
        }
    }

    // Happy paths

    function test_read_AcceptsUpdatedAtEqualToBlockTimestamp() public {
        beacon.set(INITIAL_INDEX, block.timestamp);
        assertEq(_read(), uint128(INITIAL_INDEX), "age 0 is fresh");
    }

    function test_read_AcceptsUpdatedAtEqualToLatency() public {
        beacon.set(INITIAL_INDEX, block.timestamp - LATENCY);
        assertEq(_read(), uint128(INITIAL_INDEX), "age == LATENCY is still fresh");
    }

    function test_read_AcceptsAgeEqualToCustomLatency() public {
        uint256 custom = 1 hours;
        beacon.set(INITIAL_INDEX, block.timestamp - custom);
        assertEq(SafeBeaconIndex.read(IBeacon(address(beacon)), custom), uint128(INITIAL_INDEX));
    }

    function test_read_AcceptsMinIndex() public {
        beacon.set(MIN_INDEX_X96, block.timestamp);
        assertEq(_read(), uint128(MIN_INDEX_X96), "min index is inclusive");
    }

    function test_read_AcceptsMaxIndex() public {
        beacon.set(MAX_INDEX_X96, block.timestamp);
        assertEq(_read(), uint128(MAX_INDEX_X96), "max index is inclusive");
    }

    function _read() internal view returns (uint128) {
        return this.readBeaconIndex(IBeacon(address(beacon)), LATENCY);
    }

    /// @dev Provides the external call boundary needed by `vm.expectRevert` for the library's validation.
    function readBeaconIndex(IBeacon beacon_, uint256 latency_) external view returns (uint128) {
        return SafeBeaconIndex.read(beacon_, latency_);
    }

    function test_read_AcceptsInteriorIndexAndAge() public {
        beacon.set(INITIAL_INDEX, block.timestamp - LATENCY / 2);
        assertEq(_read(), uint128(INITIAL_INDEX));
    }
}
