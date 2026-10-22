// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {PerpMock} from "test/mocks/PerpMock.sol";
import {Base} from "test/Base.sol";

import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {IPricing} from "src/interfaces/modules/IPricing.sol";

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {FlatFees, SettableMarginRatios} from "test/utils/PerpTestModules.sol";
import {IMarginRatios} from "src/interfaces/modules/IMarginRatios.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {TakerActionExpected} from "test/utils/TakerActionExpected.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

contract NarrowPriceImpact is IPriceImpact {
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    uint256 internal constant MIN_FACTOR = 0.99e18;
    uint256 internal constant MAX_FACTOR = 1.01e18;

    function sqrtPriceBounds(uint256 ammPrice, uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        sqrtMin = ammPrice.mulWad(MIN_FACTOR).mulSqrt(Q96);
        sqrtMax = ammPrice.mulWad(MAX_FACTOR).mulSqrt(Q96);
    }
}

contract SpotIndexPricing is IPricing {
    using SafeCastLib for *;

    function fairPrice(uint256 ammPrice, uint256 index, uint256, uint256) external pure returns (uint256) {
        return FixedPointMathLib.avg(ammPrice, index);
    }
}

contract AmmPricing is IPricing {
    using SafeCastLib for *;

    function fairPrice(uint256 ammPrice, uint256, uint256, uint256) external pure returns (uint256) {
        return ammPrice;
    }
}

abstract contract LiquidationTestBase is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    uint256 internal constant MIN_FACTOR = 0.99e18;
    uint256 internal constant MAX_FACTOR = 1.01e18;
    uint8 internal constant LIQ_OK = 0;
    uint8 internal constant LIQ_NOT_LIQUIDATABLE = 1;
    uint8 internal constant LIQ_HEALTH_NOT_IMPROVED = 2;
    uint8 internal constant LIQ_PRICE_IMPACT = 3;
    uint256 internal thinBookNonce;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
        upgradeToPerpMock(perp);
    }

    function _assertTerminalLiquidation(uint256 posId, bool insolvent) internal {
        address holder = perp.positionOwner(posId);
        Position memory before = perp.positions(posId);
        Cumulatives memory cumls = perp.cumulatives();
        (int256 funding, uint256 utilization, uint256 reserve) =
            TakerActionExpected.settlement(before, perp.takerDetails(posId), cumls);
        uint128 amount = uint128(before.delta.amount0().abs());
        int256 closeDelta = -int256(before.delta.amount0());
        SwapResult memory expected =
            TakerActionExpected.swap(perp, closeDelta, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE);
        BalanceDelta netDelta = before.delta + expected.delta;
        assertEq(netDelta.amount0(), 0, "fixture fills the terminal close");
        int256 equityBeforeReward =
            int256(uint256(before.margin)) - funding - int256(utilization) - expected.totalFeeAmt + netDelta.amount1();
        uint256 nominal = uint256(amount).fullMulDiv(perp.previewPosition(posId).markPrice, Q96)
            .fullMulDiv(modules.fees.liqFee(), E6);
        uint256 reward = insolvent ? 0 : nominal;
        if (insolvent) assertLt(equityBeforeReward, 0);
        else assertGt(equityBeforeReward, int256(reward), "fixture pays nominal reward and positive residual");
        uint256 ownerPayout = insolvent ? 0 : uint256(equityBeforeReward) - reward;
        FundingState memory fundedBefore = perp.fundingState();
        int256 inventoryAfter = TakerActionExpected.inventoryAfter(perp, closeDelta);
        SolvencyState memory solvencyBefore = perp.solvencyState();
        FeeFund memory fundBefore = perp.feeFund();
        uint256 insuranceAvailable = fundBefore.insurance + expected.insuranceFeeAmt + reserve;
        uint256 deficit = insolvent ? uint256(-equityBeforeReward) : 0;
        uint256 covered = deficit.min(insuranceAvailable);
        if (insolvent) assertGt(deficit, insuranceAvailable, "fixture creates uncovered debt");
        uint256 ownerBefore = USDC.balanceOf(holder);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 liquidatorBefore = USDC.balanceOf(users.liquidator);
        uint256 perpBefore = USDC.balanceOf(address(perp));
        OpenInterest memory oi = perp.openInterest();
        if (before.delta.amount0() > 0) oi.long -= amount;
        else oi.short -= amount;

        PhysicalCapacity memory physical = _physicalAfterSwap(closeDelta);
        (int24 tickBefore,,,) = perp.poolState();
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(physical);
        vm.expectEmit(address(perp));
        emit IPerp.TicksCrossed(tickBefore, TakerActionExpected.tickAfter(perp, closeDelta), closeDelta < 0);
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(oi);
        if (reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRealized(posId, reserve, 0, reserve);
        }
        if (insolvent) {
            vm.expectEmit(address(perp));
            emit IPerp.BadDebtAccounted(deficit, covered, insuranceAvailable - covered, uint128(deficit - covered));
        }
        uint128 marginAfterFees =
            uint128(uint256(solvencyBefore.totalMargin) + covered - expected.feeFundFeeAmt - reserve);
        if (expected.feeFundFeeAmt != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.SwapFeesRemovedFromMargin(expected.feeFundFeeAmt, marginAfterFees + uint128(reserve));
        }
        if (reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRemovedFromMargin(reserve, marginAfterFees);
        }
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-(ownerPayout).toInt128(), marginAfterFees - uint128(ownerPayout));
        vm.expectEmit(address(perp));
        emit IPerp.TakerClosed(posId, holder, 0, expected, funding, utilization, netDelta, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(posId, users.liquidationFeeRecipient, amount, reward);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-(reward).toInt128(), marginAfterFees - uint128(ownerPayout + reward));
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posId, holder, address(0));
        vm.prank(users.liquidator);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, amount);

        assertEq(abi.encode(PerpMock(address(perp)).rawPhysicalCapacity()), abi.encode(physical));
        assertEq(abi.encode(perp.positions(posId)), abi.encode(Position(toBalanceDelta(0, 0), 0, 0)));
        assertEq(abi.encode(perp.takerDetails(posId)), abi.encode(Taker(0, 0)));
        assertEq(perp.positionOwner(posId), address(0));
        assertEq(abi.encode(perp.openInterest()), abi.encode(oi));
        assertEq(perp.fundingState().baseX96, fundedBefore.baseX96 + closeDelta * int256(Q96));
        assertEq(perp.fundingState().makerLiquidity, fundedBefore.makerLiquidity);
        assertEq(perp.fundingState().inventoryX96, inventoryAfter);
        assertEq(USDC.balanceOf(holder), ownerBefore + ownerPayout);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore + reward);
        assertEq(USDC.balanceOf(users.liquidator), liquidatorBefore);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - ownerPayout - reward);
        assertEq(perp.solvencyState().badDebt, deficit - covered);
        assertEq(
            perp.solvencyState().totalMargin,
            solvencyBefore.totalMargin + covered - expected.feeFundFeeAmt - reserve - ownerPayout - reward
        );
        assertEq(perp.feeFund().protocolFees, fundBefore.protocolFees + expected.protocolFeeAmt);
        assertEq(perp.feeFund().creatorFees, fundBefore.creatorFees + expected.creatorFeeAmt);
        assertEq(perp.feeFund().insurance, insuranceAvailable - covered);
    }

    function assertLiquidationRow(uint256 victim, uint256 size, uint8[5] memory expected) internal {
        uint256[5] memory pcts = [uint256(1), 5, 10, 25, 50];
        for (uint256 i; i < 5; ++i) {
            assertLiquidationOutcome(victim, size * pcts[i] / 100, expected[i]);
        }
    }

    function assertLiquidationOutcome(uint256 victim, uint256 amount, uint8 outcome) internal {
        uint256 snapshot = vm.snapshotState();
        Position memory before = perp.positions(victim);
        address ownerBefore = perp.positionOwner(victim);
        expectOutcome(outcome);
        perp.liquidateTaker(victim, users.liquidationFeeRecipient, uint128(amount));
        if (outcome == LIQ_OK) {
            assertEq(perp.positions(victim).delta.amount0(), before.delta.amount0() - int128(int256(amount)));
            assertEq(
                perp.positionOwner(victim),
                amount == uint256(uint128(before.delta.amount0())) ? address(0) : ownerBefore
            );
        }
        vm.revertToState(snapshot);
    }

    function assertBackstopOutcome(uint256 victim, uint8 outcome) internal {
        uint256 snapshot = vm.snapshotState();
        deal(USDC, address(this), 100e6);
        USDC.safeApprove(address(perp), 100e6);
        expectOutcome(outcome);
        perp.backstopTaker(victim, 100e6, address(this), EXPIRE_AFTER);
        if (outcome == LIQ_OK) assertEq(perp.positionOwner(victim), address(this));
        vm.revertToState(snapshot);
    }

    function expectOutcome(uint8 outcome) internal {
        if (outcome == LIQ_NOT_LIQUIDATABLE) vm.expectRevert(Errors.NotLiquidatable.selector);
        else if (outcome == LIQ_HEALTH_NOT_IMPROVED) vm.expectRevert(Errors.HealthNotImproved.selector);
        else if (outcome == LIQ_PRICE_IMPACT) vm.expectRevert(Errors.PriceImpactTooHigh.selector);
    }

    function openThinBookVictim(uint256 healthE6, IMarginRatios ratios)
        internal
        returns (uint256 victim, uint256 size)
    {
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.fees = new FlatFees(100, 1000, 20000, 0, 0, 10000);
        perp = createPerp(m);
        openThinBookMaker(1_000e6, 33000, 45000, 5e7);
        (uint256 deep, address deepHolder) = openThinBookMaker(3_000e6, 38700, 39540, 5e9);
        victim = openThinBookTaker(6.5e6, 1e6);

        vm.prank(deepHolder);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: deep,
                marginDelta: 0,
                liquidityDelta: -int128(5e9),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        Position memory pos = perp.positions(victim);
        size = uint256(int256(pos.delta.amount0()));
        int256 cash = int256(uint256(pos.margin)) + pos.delta.amount1();
        uint256 targetMark = uint256(-cash).fullMulDiv(Q96 * E6, size * (E6 - healthE6));
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtTarget = uint160(targetMark.mulSqrt(Q96));
        openThinBookTaker(100e6, -int256(SqrtPriceMath.getAmount0Delta(sqrtTarget, sqrtPrice, liquidity, true)));
        (,, uint256 ammPrice,) = perp.poolState();
        updateBeacon(ammPrice);
    }

    function openThinBookMaker(uint128 margin, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 posId, address holder)
    {
        return openFundedMaker(perp, margin, tickLower, tickUpper, liquidity);
    }

    function openThinBookTaker(uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        (posId,) = openFundedTaker(perp, margin, perpDelta);
    }

    function dragMarkUntilLiquidatable(uint256 priceImpactBound, uint256 pushAboveMark)
        internal
        returns (uint256 minutesToLiquidatable, int256 draggerPnl)
    {
        (Modules memory m,) = productionModules(0.1e18, priceImpactBound);
        perp = createPerp(m);
        openThinBookMaker(1_000_000e6, 33000, 45000, 30e9);
        uint256 victim = openThinBookTaker(55e6, -10e6);

        uint256 startBalance = USDC.balanceOf(users.attacker);
        uint256[] memory pushes = new uint256[](60);
        uint256 pushCount;
        uint256 timestamp = block.timestamp;
        for (uint256 i; i < 60; ++i) {
            if (perp.previewPosition(victim).liquidatable) {
                minutesToLiquidatable = i;
                break;
            }
            uint256 mark = perp.previewPosition(victim).markPrice;
            (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
            uint160 target = uint160(mark.mulWad(1e18 + pushAboveMark).mulSqrt(Q96));
            if (target > sqrtPrice) {
                uint256 perps = SqrtPriceMath.getAmount0Delta(sqrtPrice, target, liquidity, false);
                if (perps > 2) {
                    pushes[pushCount++] = openDraggerTaker(int256(perps), perps.fullMulDiv(mark, Q96) / 5 + 10e6);
                }
            }
            timestamp += 1 minutes;
            vm.warp(timestamp);
            perp.touch();
        }
        assertGt(minutesToLiquidatable, 0, "victim became liquidatable");

        vm.prank(users.attacker);
        perp.liquidateTaker(victim, users.attacker, 10e6);
        assertEq(perp.positionOwner(victim), address(0), "victim fully liquidated");

        // the dragger unwinds one push a minute, oldest first, each close inside the price-impact band
        for (uint256 i; i < pushCount; ++i) {
            int256 size = int256(perp.positions(pushes[i]).delta.amount0());
            vm.prank(users.attacker);
            perp.adjustTaker(AdjustTakerParams(pushes[i], 0, -size, 0, type(uint256).max, true, EXPIRE_AFTER));
            assertEq(perp.positionOwner(pushes[i]), address(0), "dragger closed the push");
            timestamp += 1 minutes;
            vm.warp(timestamp);
            perp.touch();
        }
        draggerPnl = int256(USDC.balanceOf(users.attacker)) - int256(startBalance);
    }

    function openDraggerTaker(int256 perpDelta, uint256 margin) internal returns (uint256 posId) {
        vm.prank(users.attacker);
        posId = perp.openTaker(
            OpenTakerParams(
                users.attacker, uint128(margin), perpDelta, type(uint256).max, type(uint256).max, EXPIRE_AFTER
            )
        );
    }

    function _assertPartialRewardCappedByReserve(bool long) internal {
        uint256 victimId = _issue363OpenAtHealth(0.03e6, long);
        PositionPreview memory before = perp.previewPosition(victimId);
        uint128 size = fullTakerAmount(victimId);
        uint128 slice = size / 10;
        uint256 nominal = uint256(slice).fullMulDiv(before.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 snapshot = vm.snapshotState();
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore, "initial slice pays zero");
        Position memory remainder = perp.positions(victimId);
        (uint256 value, int256 pnl) = PerpLogic.valPnl(remainder.delta, before.markPrice);
        uint256 reserve = _issue363CloseReserve(before.markPrice, size - slice, value, long);
        int256 equity = int256(uint256(remainder.margin)) + pnl;
        uint256 wantedFee = nominal / 2;
        int256 deposit = int256(reserve + wantedFee) - equity;
        assertGt(deposit, 0);
        vm.revertToState(snapshot);

        address holder = perp.positionOwner(victimId);
        deal(USDC, holder, uint256(deposit));
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), uint256(deposit));
        perp.adjustTaker(takerMarginParams(victimId, int128(deposit)));
        vm.stopPrank();
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(victimId, users.liquidationFeeRecipient, slice, wantedFee);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);

        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(paid, wantedFee, "only collateral above the remainder reserve is payable");
        assertGt(paid, 0);
        assertLt(paid, nominal);
        remainder = perp.positions(victimId);
        (, pnl) = PerpLogic.valPnl(remainder.delta, before.markPrice);
        assertEq(int256(uint256(remainder.margin)) + pnl, int256(reserve));
    }

    function _issue363SliceLiquidation(uint256 victimId, uint128 slice, uint256 partials)
        internal
        returns (uint256 reward, int256 systemLoss)
    {
        int256 netBefore =
            int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt));
        uint256 balanceBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        for (uint256 i; i < partials; ++i) {
            vm.prank(users.liquidator);
            perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);
        }
        if (partials != 0) {
            vm.expectRevert(Errors.HealthNotImproved.selector);
            vm.prank(users.liquidator);
            perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);
        }
        uint128 rest = uint128(perp.positions(victimId).delta.amount0());
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, rest);
        assertEq(perp.positionOwner(victimId), address(0), "victim fully liquidated");
        reward = USDC.balanceOf(users.liquidationFeeRecipient) - balanceBefore;
        systemLoss =
            netBefore - (int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt)));
    }

    function _issue363OpenExecutionInsolventVictim() internal returns (uint256 victimId) {
        victimId = _issue363OpenLong();
        Position memory pos = perp.positions(victimId);
        uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
        uint256 size = uint256(uint128(pos.delta.amount0()));
        uint256 markUsd = (entryCost - pos.margin) * 1e6 / (size * 9915 / 10000);
        updateBeacon(markUsd * Q96 / 1e6);
        _issue363MovePoolToMark(victimId);
    }

    function _issue363OpenLongAtHealth(uint256 healthE6) internal returns (uint256 victimId) {
        victimId = _issue363OpenAtHealth(healthE6, true);
    }

    function _issue363OpenAtHealth(uint256 healthE6, bool long) internal returns (uint256 victimId) {
        victimId = _issue363Open(long);
        Position memory pos = perp.positions(victimId);
        int128 amt0 = pos.delta.amount0();
        uint256 size = amt0 < 0 ? uint256(uint128(-amt0)) : uint256(uint128(amt0));
        uint256 mark;
        if (long) {
            assertGt(amt0, 0, "long");
            uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
            mark = (entryCost - pos.margin).fullMulDiv(Q96 * E6, size * (E6 - healthE6));
        } else {
            assertLt(amt0, 0, "short");
            assertGt(pos.delta.amount1(), 0, "short quote");
            uint256 proceeds = uint256(uint128(pos.delta.amount1()));
            mark = (uint256(pos.margin) + proceeds).fullMulDiv(Q96 * E6, size * (E6 + healthE6));
        }
        updateBeacon(mark);
        _issue363MovePoolToMark(victimId);
    }

    function _issue363OpenLong() internal returns (uint256 victimId) {
        victimId = _issue363Open(true);
    }

    function _issue363Open(bool long) internal returns (uint256 victimId) {
        (Modules memory m,) = productionModules(0.02e18, 0.02e18);
        perp = createPerp(m);
        openThinBookMaker(10_000_000e6, 36870, 40950, 2e10);
        victimId = openThinBookTaker(150e6, long ? int256(24e6) : -int256(24e6));
    }

    function _issue363MovePoolToMark(uint256 victimId) internal {
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtMark = uint160(perp.previewPosition(victimId).markPrice.mulSqrt(Q96));
        if (sqrtMark == sqrtPrice || liquidity == 0) return;
        // Selling moves the pool down; buying moves it up. The unsigned delta has no direction.
        uint256 abs0 = SqrtPriceMath.getAmount0Delta(sqrtMark, sqrtPrice, liquidity, false);
        int256 amt0 = sqrtMark < sqrtPrice ? -int256(abs0) : int256(abs0);
        if (amt0 == 0) return;
        openThinBookTaker(100_000e6, amt0);
    }

    function _healthE6(uint256 posId) internal view returns (uint256) {
        PositionPreview memory pv = perp.previewPosition(posId);
        if (pv.equity <= 0 || pv.value == 0) return 0;
        return uint256(pv.equity).fullMulDiv(E6, pv.value);
    }

    function _issue363CloseReserve(uint256 markPrice, uint256 perps, uint256 valAtMark, bool long)
        internal
        view
        returns (uint256)
    {
        if (perps == 0) return 0;
        Modules memory m = perp.modules();
        (uint256 sqrtMin, uint256 sqrtMax) = m.priceImpact.sqrtPriceBounds(0, 0, 0, 0, markPrice);
        int128 amount0 = long ? (perps).toInt128() : -(perps).toInt128();
        return PerpLiquidationLogic.takerCloseReserve(
            amount0, valAtMark, sqrtMin, sqrtMax, m.fees.maxSwapFee() + MAX_PROTOCOL_FEE
        );
    }

    function _sqrtStartForSell(uint160 sqrtEnd, uint160 sqrtHi, uint128 liquidity, uint256 size)
        internal
        pure
        returns (uint160)
    {
        if (SqrtPriceMath.getAmount0Delta(sqrtEnd, sqrtHi, liquidity, false) < size) return sqrtHi;
        uint160 lo = sqrtEnd;
        uint160 hi = sqrtHi;
        for (uint256 i; i < 64; ++i) {
            uint160 mid = uint160((uint256(lo) + uint256(hi)) / 2);
            if (SqrtPriceMath.getAmount0Delta(sqrtEnd, mid, liquidity, false) >= size) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    function _issue363MovePoolToward(uint160 sqrtTarget) internal {
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        if (sqrtTarget == sqrtPrice || liquidity == 0) return;
        uint256 abs0 = SqrtPriceMath.getAmount0Delta(sqrtTarget, sqrtPrice, liquidity, false);
        int256 amt0 = sqrtTarget < sqrtPrice ? -int256(abs0) : int256(abs0);
        if (amt0 == 0) return;
        openThinBookTaker(100_000e6, amt0);
    }

    function _physicalAfterSwap(int256 amount) internal view returns (PhysicalCapacity memory raw) {
        raw = PerpMock(address(perp)).rawPhysicalCapacity();
        uint256 moved = uint256(amount > 0 ? amount : -amount) << 64;
        if (amount > 0) {
            raw.longCloseX64 += moved;
            raw.shortCloseX64 -= moved;
        } else {
            raw.longCloseX64 -= moved;
            raw.shortCloseX64 += moved;
        }
    }

    function _zeroMarginPartial() internal returns (uint256 id, uint128 amount) {
        openTaker(takerParams(users.taker1, 30e6, 0.8e6));
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setTakerMarginRatios(0.6e6, 0.55e6, 0.02e6);
        FlatFees noReward = new FlatFees(100, 1000, 10000, 0.01e18, 0.01e18, 0);
        vm.prank(perp.governor());
        perp.setFeesModule(noReward);
        id = posIds.taker1;
        amount = fullTakerAmount(id) / 10;
        SwapResult memory sr = TakerActionExpected.swap(
            perp, -int256(uint256(amount)), MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, 100, 1000, 10000
        );
        int256 settled = perp.previewPosition(id).settledMargin;
        uint128 margin = uint256(int256(uint256(perp.positions(id).margin)) - settled + sr.totalFeeAmt).toUint128();
        PerpMock(address(perp)).setPositionMargin(id, margin);
    }

    function _assertPartialNoFold(uint256 id, uint128 amount) internal {
        Position memory pos = perp.positions(id);
        PositionPreview memory pv = perp.previewPosition(id);
        Cumulatives memory cumls = perp.cumulatives();
        SwapResult memory sr = TakerActionExpected.swap(
            perp, -int256(uint256(amount)), MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, 100, 1000, 10000
        );
        pos.delta = pos.delta + sr.delta;
        pos.margin = uint256(pv.settledMargin - sr.totalFeeAmt).toUint128();
        pos.lastCumlFundingX96 = cumls.fundingX96;
        uint128 total = perp.solvencyState().totalMargin;
        FeeFund memory fund = perp.feeFund();
        uint256 owner = USDC.balanceOf(perp.positionOwner(id));
        uint256 recipient = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        PhysicalCapacity memory physical = _physicalAfterSwap(-int256(uint256(amount)));
        int256 inventory = TakerActionExpected.inventoryAfter(perp, -int256(uint256(amount)));
        int256 base = perp.fundingState().baseX96;
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.QuoteFolded(0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.TakerAdjusted(
            id,
            perp.positionOwner(id),
            0,
            sr,
            pv.pendingFunding,
            pv.pendingUtil,
            pos.delta,
            pos.margin,
            pos.lastCumlFundingX96
        );
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(id, users.liquidationFeeRecipient, amount, 0);
        expectNoOwnerUpdate(perp);
        vm.prank(users.liquidator);
        perp.liquidateTaker(id, users.liquidationFeeRecipient, amount);
        assertEq(abi.encode(perp.positions(id)), abi.encode(pos));
        assertEq(
            abi.encode(perp.takerDetails(id)),
            abi.encode(Taker(cumls.longUtilPaymentsX96, cumls.longReserveUtilPaymentsX96))
        );
        assertEq(abi.encode(PerpMock(address(perp)).rawPhysicalCapacity()), abi.encode(physical));
        assertEq(perp.fundingState().inventoryX96, inventory);
        assertEq(perp.fundingState().baseX96, base - int256(uint256(amount)) * INT_Q96);
        assertEq(perp.solvencyState().totalMargin, total - sr.feeFundFeeAmt - pv.pendingReserveUtil);
        assertEq(perp.feeFund().protocolFees, fund.protocolFees + sr.protocolFeeAmt);
        assertEq(perp.feeFund().creatorFees, fund.creatorFees + sr.creatorFeeAmt);
        assertEq(perp.feeFund().insurance, fund.insurance + sr.insuranceFeeAmt + pv.pendingReserveUtil);
        assertEq(USDC.balanceOf(perp.positionOwner(id)), owner);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipient);
        assertEq(USDC.balanceOf(address(perp)), perpBalance);
    }
}
