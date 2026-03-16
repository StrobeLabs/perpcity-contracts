// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {console2 as console} from "forge-std/console2.sol";

contract OpenMakerTest is Base {
    using SafeCastLib for *;

    function test_openMaker() public {
        (, Perp perp, PoolId poolId) = deployBeaconAndPerp();

        // state before
        (, uint24 liqMr) = perp.MARGIN_RATIOS().makerMarginRatios();

        deal(USDC, OPEN_MAKER_CALLER, MAKER_MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MAKER_MARGIN);

        uint256 gasBefore = gasleft();
        vm.prank(OPEN_MAKER_CALLER);
        uint256 posId = perp.openMaker(MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN);
        console.log("gas used", gasBefore - gasleft());

        // position
        IPerp.Position memory pos = position(perp, posId);
        assertEq(perp.ownerOf(posId), MAKER_HOLDER);
        assertEq(pos.margin, MAKER_MARGIN);
        assertEq(pos.delta.amount0(), -1235101);
        assertEq(pos.delta.amount1(), -75303541);
        assertEq(pos.lastCumlFundingX96, 0);
        assertEq(pos.liqMarginRatio, liqMr);
        
        // maker details
        IPerp.MakerDetails memory makerDetails = makerDetails(perp, posId);
        assertEq(makerDetails.liquidity, LIQUIDITY.toInt128());
        assertEq(makerDetails.tickLower, TICK_LOWER);
        assertEq(makerDetails.tickUpper, TICK_UPPER);
        assertEq(makerDetails.lastCumlFundingBelowX96, 0);
        assertEq(makerDetails.lastCumlFundingWithinX96, 0);
        assertEq(makerDetails.lastCumlFundingDivSqrtPWithinX96, 0);

        // uniswap pool state
        uint128 liquidity = StateLibrary.getLiquidity(poolManager, poolId);
        assertEq(liquidity, LIQUIDITY);

        // balances
        uint256 perpBalance = SafeTransferLib.balanceOf(USDC, address(perp));
        uint256 callerBalance = SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER);
        assertEq(perpBalance, MAKER_MARGIN);
        assertEq(callerBalance, 0);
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