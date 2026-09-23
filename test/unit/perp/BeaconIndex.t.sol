// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {ConfigurableBeacon, FixedBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";

contract BeaconIndexTest is Base {
    using SafeTransferLib for address;

    Perp public perp;
    ConfigurableBeacon public beacon;
    uint256 public makerPosId;
    uint256 public takerPosId;

    function setUp() public override {
        super.setUp();
        // Fixture LATENCY is 24h; warp past it so `block.timestamp - LATENCY` cannot underflow.
        vm.warp(LATENCY + 1 days);

        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        beacon = _installConfigurableBeacon(INITIAL_INDEX, block.timestamp);

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();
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
        perp.openMaker(maker1Params);

        vm.expectRevert(err);
        perp.openTaker(taker1Params);

        vm.prank(MAKER_1_HOLDER);
        vm.expectRevert(err);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );

        vm.prank(TAKER_1_HOLDER);
        vm.expectRevert(err);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        vm.expectRevert(err);
        perp.liquidateMaker(makerPosId, LIQUIDATION_FEE_RECIPIENT, 1);

        vm.expectRevert(err);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, 1);

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectRevert(err);
        perp.backstopMaker(makerPosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.expectRevert(err);
        perp.backstopTaker(takerPosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();
    }
}
