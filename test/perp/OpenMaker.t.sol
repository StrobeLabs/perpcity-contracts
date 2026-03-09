// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";

contract OpenMakerTest is Base {
    address public immutable OPEN_MAKER_CALLER = makeAddr("maker");
    address public immutable MAKER_HOLDER = makeAddr("makerHolder");

    uint256 public immutable MARGIN = 1000e6;
    uint128 public immutable LIQUIDITY = 1000;
    int24 public immutable TICK_LOWER = 36870;
    int24 public immutable TICK_UPPER = 39120;
    uint128 public immutable MAX_AMT0_IN = type(uint128).max;
    uint128 public immutable MAX_AMT1_IN = type(uint128).max;

    function test_openMaker() public {
        (, Perp perp) = deployBeaconAndPerp();

        deal(USDC, OPEN_MAKER_CALLER, MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MARGIN);

        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(MAKER_HOLDER, MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN);

        // asserts
        
    }

    // function test_openMaker_reverts_MarginTooLow() public {
        
    // }

    // function test_openMaker_reverts_LiquidityTooLow() public {

    // }

    // function test_openMaker_reverts_TicksOutOfBounds() public {

    // }

    // function test_openMaker_reverts_ZeroDelta() public {

    // }

    // function test_openMaker_reverts_NotionalTooLow() public {

    // }

    // function test_openMaker_reverts_MarginRatioTooLow() public {

    // }

    // max amounts passed

    // something about transfer fails no money approved
}