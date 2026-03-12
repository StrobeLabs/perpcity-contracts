// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "../../src/Perp.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, Q96, SCALE_1E6} from "../../src/libraries/Constants.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {console2 as console} from "forge-std/console2.sol";

contract OpenTakerTest is Base {
    using FixedPointMathLib for *;

    function test_openTaker_long() public {
        (, Perp perp, PoolId poolId) = deployBeaconAndPerp();
        openMaker(perp);

        // state before
        (, uint24 liqMr) = perp.MARGIN_RATIOS().takerMarginRatios();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = perp.FEES().fees();
        uint256 protocolFee = perp.PERP_FACTORY().protocolFee();
        uint256 totalFee = creatorFee + insuranceFee + lpFee + protocolFee;

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
        uint256 gasBefore = gasleft();
        uint256 posId = perp.openTaker(TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA, MAX_AMT1_IN);
        console.log("gas used", gasBefore - gasleft());
        vm.stopPrank();

        // position
        IPerp.Position memory pos = position(perp, posId);
        assertEq(perp.ownerOf(posId), TAKER_HOLDER);
        assertEq(pos.margin, 9769481);
        assertEq(pos.delta.amount0(), TAKER_LONG_PERP_DELTA);
        assertEq(pos.delta.amount1(), -20582152);
        assertEq(pos.lastCumlFundingX96, 0);
        assertEq(pos.liqMarginRatio, liqMr);

        // taker details
        IPerp.TakerDetails memory takerDetails = takerDetails(perp, posId);
        assertEq(takerDetails.lastCumlBadDebtX96, 0);
        assertEq(takerDetails.lastCumlUtilFeesX96, 0);

        // uniswap state
        (uint160 sqrtPriceX96,int24 tick,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertEq(sqrtPriceX96, 576534569906639578368723150862);
        assertEq(tick, 39696);

        // perp state
        // TODO

        // balances
        // TODO
    }

    function test_openTaker_short() public {

    }
}