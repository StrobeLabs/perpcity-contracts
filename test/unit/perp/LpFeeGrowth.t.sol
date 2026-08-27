// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";

contract LpFeeGrowthTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function test_lpFeesAccrueToLiquidityUsedBeforeFinalTick() public {
        int24 boundaryTick = 39300;
        uint256 makerAPosId =
            openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, 400e6, MAKER_1_TICK_LOWER, boundaryTick, MAKER_1_LIQUIDITY);
        uint256 makerBPosId =
            openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, 400e6, boundaryTick, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY);

        Position memory makerABefore = position(perp, makerAPosId);
        Position memory makerBBefore = position(perp, makerBPosId);

        uint256 takerPosId = openTaker(TAKER_1_OPENER, TAKER_1_HOLDER, 0.8e6);
        Position memory taker = position(perp, takerPosId);
        uint256 lpFeeCharged = lpFeeChargedToTaker(taker);

        collectMakerFees(makerAPosId, MAKER_1_HOLDER);
        collectMakerFees(makerBPosId, MAKER_2_HOLDER);

        uint256 makerAFee = position(perp, makerAPosId).margin - makerABefore.margin;
        uint256 makerBFee = position(perp, makerBPosId).margin - makerBBefore.margin;

        assertGt(makerAFee, 0);
        assertGt(makerBFee, 0);
        assertLt(makerBFee, lpFeeCharged);
        assertLe(makerAFee + makerBFee, lpFeeCharged);
    }

    function openMaker(
        address opener,
        address holder,
        uint128 margin,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    ) internal returns (uint256 posId) {
        deal(USDC, opener, margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function openTaker(address opener, address holder, int256 perpDelta) internal returns (uint256 posId) {
        deal(USDC, opener, TAKER_1_MARGIN);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: holder,
                margin: TAKER_1_MARGIN,
                perpDelta: perpDelta,
                amt1Limit: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function collectMakerFees(uint256 posId, address holder) internal {
        vm.prank(holder);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );
    }

    function lpFeeChargedToTaker(Position memory taker) internal view returns (uint256) {
        uint256 volume = taker.delta.amount1().abs();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees(0, PricePair(0, 0), PricePair(0, 0));
        uint256 nonLpFees = volume.fullMulDivUp(creatorFee, E6) + volume.fullMulDivUp(insuranceFee, E6)
            + volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint256 maxLpFee = volume.fullMulDivUp(lpFee, E6);
        uint256 totalFees = TAKER_1_MARGIN - taker.margin;

        assertLe(totalFees - nonLpFees, maxLpFee);
        return totalFees - nonLpFees;
    }
}
