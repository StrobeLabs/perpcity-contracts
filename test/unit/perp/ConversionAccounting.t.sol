// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Constants.sol";

contract ConversionAccountingTest is Base {
    using SafeTransferLib for address;

    function _market() internal returns (Perp p, uint256 id, IFees fees) {
        Modules memory m = modules;
        m.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        m.marginRatios = new FlatMarginRatios(0.1e6, 0.09e6, 0.08e6, 0.1e6, 0.05e6, 0.02e6);
        m.priceImpact = new WidePriceImpact();
        vm.mockCall(address(FUNDING), abi.encodeWithSelector(IFunding.funding.selector), abi.encode(int88(0)));
        vm.mockCall(address(PRICING), abi.encodeWithSelector(IPricing.fairPrice.selector), abi.encode(50 * Q96));
        p = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, m, EMA_WINDOW, "conversion")
        );
        deal(USDC, address(this), 1200e6);
        USDC.safeApprove(address(p), type(uint256).max);
        id = p.openMaker(
            OpenMakerParams(
                address(this),
                100e6,
                MAKER_1_TICK_LOWER,
                MAKER_1_TICK_UPPER,
                MAKER_1_LIQUIDITY * 10,
                MAX_AMT0_IN,
                MAX_AMT1_IN
            )
        );
        p.openMaker(
            OpenMakerParams(
                address(this),
                1000e6,
                MAKER_2_TICK_LOWER,
                MAKER_2_TICK_UPPER,
                MAKER_2_LIQUIDITY * 100,
                MAX_AMT0_IN,
                MAX_AMT1_IN
            )
        );
        p.openTaker(OpenTakerParams(address(this), 100e6, -10e6, 0));
        vm.mockCall(address(PRICING), abi.encodeWithSelector(IPricing.fairPrice.selector), abi.encode(35 * Q96));
        fees = m.fees;
    }

    function test_conversionPreservesEquityWithoutPhantomDebt() public {
        (Perp p, uint256 id,) = _market();
        (, uint160 sqrtPrice,,) = p.poolState();
        Position memory beforePosition = p.positions(id);
        Maker memory maker = p.makerDetails(id);
        (, int256 pnl) = PerpLogic.valPnl(
            beforePosition.delta,
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(maker.tickLower),
            TickMath.getSqrtPriceAtTick(maker.tickUpper),
            maker.liquidity,
            35 * Q96
        );
        int256 beforeEquity = int256(uint256(beforePosition.margin)) + pnl;
        (, uint256 usd) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(maker.tickLower),
            TickMath.getSqrtPriceAtTick(maker.tickUpper),
            maker.liquidity
        );
        int256 cash = int256(uint256(beforePosition.margin)) + beforePosition.delta.amount1() + int256(usd);
        assertLt(cash, 0, "quote liability exceeds margin");
        assertGt(beforeEquity, 0, "perp asset keeps the maker solvent");
        uint128 debtBefore = p.solvencyState().badDebt;
        p.liquidateMaker(id, LIQUIDATION_FEE_RECIPIENT, maker.liquidity);
        Position memory afterPosition = p.positions(id);
        (, int256 afterPnl) = PerpLogic.valPnl(afterPosition.delta, 35 * Q96);
        assertApproxEqAbs(int256(uint256(afterPosition.margin)) + afterPnl, beforeEquity, 2);
        assertEq(
            p.solvencyState().badDebt, debtBefore, "conversion must not forgive quote debt or book a cash-only deficit"
        );
    }

    function _equityAndReserve(Perp p, uint256 id) internal view returns (int256 equity, uint256 reserve) {
        Position memory pos = p.positions(id);
        Maker memory maker = p.makerDetails(id);
        uint256 perps;
        uint256 usd;
        if (maker.liquidity != 0) {
            (, uint160 sqrtPrice,,) = p.poolState();
            (perps, usd) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtPrice,
                TickMath.getSqrtPriceAtTick(maker.tickLower),
                TickMath.getSqrtPriceAtTick(maker.tickUpper),
                maker.liquidity
            );
        }
        int256 residual = int256(pos.delta.amount0()) + int256(perps);
        equity = int256(uint256(pos.margin)) + pos.delta.amount1() + int256(usd) + residual * 35;
        uint256 exposure = uint256(residual < 0 ? -residual : residual);
        reserve = (exposure * 35 * 0.05e6 + 1e6 - 1) / 1e6;
    }

    function _assertMakerReward(bool full) internal {
        (Perp p, uint256 id, IFees fees) = _market();
        uint128 liquidity = p.makerDetails(id).liquidity;
        uint128 removed = full ? liquidity : liquidity / 2;
        uint256 saved = vm.snapshotState();
        p.liquidateMaker(id, LIQUIDATION_FEE_RECIPIENT, removed);
        uint128 debtWithoutReward = p.solvencyState().badDebt;
        uint80 insuranceWithoutReward = p.feeFund().insurance;
        (int256 equityWithoutReward, uint256 reserve) = _equityAndReserve(p, id);
        assertGt(equityWithoutReward, int256(reserve));
        uint256 expectedReward = uint256(equityWithoutReward) - reserve;
        if (!full && expectedReward > p.positions(id).margin) expectedReward = p.positions(id).margin;
        assertTrue(vm.revertToState(saved));
        vm.mockCall(address(fees), abi.encodeWithSelector(IFees.liqFee.selector), abi.encode(uint24(1e6)));
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        vm.recordLogs();
        p.liquidateMaker(id, LIQUIDATION_FEE_RECIPIENT, removed);
        assertEq(p.solvencyState().badDebt, debtWithoutReward, "reward cannot create debt");
        assertEq(p.feeFund().insurance, insuranceWithoutReward, "reward cannot consume insurance");
        (int256 equityAfter, uint256 reserveAfter) = _equityAndReserve(p, id);
        assertEq(reserveAfter, reserve);
        assertEq(equityAfter, equityWithoutReward - int256(expectedReward));
        assertGe(equityAfter, int256(reserve));
        assertEq(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore, expectedReward);
        assertEq(p.makerDetails(id).liquidity, liquidity - removed);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(p)
                    && logs[i].topics[0] == keccak256("MakerLiquidated(uint256,uint128,uint256)")
            ) {
                (uint128 amount, uint256 reward) = abi.decode(logs[i].data, (uint128, uint256));
                assertEq(uint256(logs[i].topics[1]), id);
                assertEq(amount, removed);
                assertEq(reward, expectedReward);
                found = true;
            }
        }
        assertTrue(found, "maker reward event must describe the actual bounded reward");
        FeeFund memory fund = p.feeFund();
        assertEq(
            USDC.balanceOf(address(p)),
            uint256(p.solvencyState().totalMargin) + fund.insurance + fund.creatorFees + fund.protocolFees
        );
    }

    function test_makerRewardCannotCreateAdditionalDebt() public {
        _assertMakerReward(true);
    }

    function test_partialMakerRewardCannotMakeMarginNegative() public {
        _assertMakerReward(false);
    }

    function test_voluntaryConversionPreservesQuoteLiability() public {
        (Perp p, uint256 id,) = _market();
        p.adjustMaker(AdjustMakerParams(id, 0, -int128(p.makerDetails(id).liquidity), 0, 0));
        Position memory pos = p.positions(id);
        assertLt(pos.delta.amount1(), 0, "the residual quote liability must survive voluntary conversion");
        assertEq(p.solvencyState().badDebt, 0);
        assertEq(p.makerDetails(id).liquidity, 0);
    }

    function test_conversionThenClosePaysOnlyRealizedEquity() public {
        (Perp p, uint256 id,) = _market();
        p.liquidateMaker(id, LIQUIDATION_FEE_RECIPIENT, p.makerDetails(id).liquidity);
        Position memory beforePosition = p.positions(id);
        uint256 cashBefore = USDC.balanceOf(address(this));
        vm.recordLogs();
        p.adjustTaker(AdjustTakerParams(id, 0, -int256(beforePosition.delta.amount0()), 0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(p)
                    && logs[i].topics[0]
                        == keccak256(
                            "TakerClosed(uint256,(int256,uint256,int256,uint256,uint256,uint256,uint256),int256,uint256)"
                        )
            ) {
                (, SwapResult memory sr, int256 funding, uint256 util) =
                    abi.decode(logs[i].data, (uint256, SwapResult, int256, uint256));
                int256 realizedEquity = int256(uint256(beforePosition.margin)) + beforePosition.delta.amount1()
                    + sr.delta.amount1() - sr.totalFeeAmt - funding - int256(util);
                assertGt(realizedEquity, 0);
                assertEq(USDC.balanceOf(address(this)) - cashBefore, uint256(realizedEquity));
                assertEq(sr.delta.amount0(), -beforePosition.delta.amount0());
                found = true;
            }
        }
        assertTrue(found, "close event must describe the actual realized equity");
        assertEq(p.solvencyState().badDebt, 0);
        FeeFund memory fund = p.feeFund();
        assertEq(
            USDC.balanceOf(address(p)),
            uint256(p.solvencyState().totalMargin) + fund.insurance + fund.creatorFees + fund.protocolFees
        );
    }
}
