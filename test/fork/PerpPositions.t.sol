// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6, Q96 } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { Maker, OpenInterest, OpenMakerParams, Position, PositionPreview } from "src/libraries/Structs.sol";

import { BaseFork } from "./BaseFork.sol";

contract PerpForkTest is BaseFork {
    using FixedPointMathLib for uint256;
    using FixedPointMathLib for int256;

    uint256 private constant BPS = 10_000;

    struct MakerRisk {
        uint128 index;
        uint128 margin;
        uint16 inventoryBps;
        uint16 shock;
    }

    struct TakerRisk {
        uint128 index;
        uint128 notional;
        uint16 marginBps;
        uint16 shock;
        uint16 elapsed;
        bool isLong;
    }

    struct LiquidationBalances {
        uint256 wallet;
        uint256 custody;
        uint256 feeRecipient;
    }

    function testFuzz_liquidatorRemovesMakerLiquidity(MakerRisk memory risk, uint16 portion, bool full) public {
        uint256 id = _openDistressedMaker(risk, false);
        PositionPreview memory before = market.previewPosition(id);
        assertTrue(before.liquidatable, "maker is eligible for liquidation");
        Maker memory maker = market.makerDetails(id);
        uint128 liquidityOut = _liquidationAmount(maker.liquidity, portion, full);
        int256 residual = full ? _makerResidual(id, maker) : int256(0);
        LiquidationBalances memory beforeBalances = _liquidationBalances(users.maker1);

        vm.prank(users.liquidator);
        market.liquidateMaker(id, users.liquidationFeeRecipient, liquidityOut);

        uint256 reward = _assertLiquidationCustody(beforeBalances, users.maker1);
        assertGt(reward, 0, "funded liquidation pays the fee recipient");
        assertEq(market.makerDetails(id).liquidity, maker.liquidity - liquidityOut);
        if (full) {
            if (residual == 0) {
                assertForkClosed(id);
                assertEq(market.openInterest(), OpenInterest(0, 0));
            } else {
                assertEq(market.positionOwner(id), users.maker1, "conversion preserves the holder");
                assertEq(market.positions(id).delta.amount0(), residual);
                assertEq(market.openInterest(), forkOpenInterest(uint128(residual.abs()), residual > 0));
                assertTakerSettled(market, id);
            }
        } else {
            assertEq(market.positionOwner(id), users.maker1);
            assertEq(forkUsdcBalance(users.maker1), beforeBalances.wallet);
            assertEq(market.openInterest(), OpenInterest(0, 0));
            _assertHealthImproved(before, assertMakerSettled(market, id));
        }
    }

    function testFuzz_liquidatorReducesOrClosesTaker(TakerRisk memory risk, uint16 portion, bool full) public {
        uint256 id = _openDistressedTaker(risk, false);
        PositionPreview memory before = market.previewPosition(id);
        uint128 size = fullTakerAmount(market, id);
        uint128 amount = _liquidationAmount(size, portion, full);
        uint256 nominalFee = uint256(amount).fullMulDiv(before.markPrice, Q96).fullMulDiv(modules.fees.liqFee(), E6);
        // Use the fee for the requested slice when checking liquidation eligibility.
        assertLt(before.equity - int256(nominalFee), _liquidationEquity(before.value, false));
        LiquidationBalances memory beforeBalances = _liquidationBalances(users.taker1);

        vm.prank(users.liquidator);
        market.liquidateTaker(id, users.liquidationFeeRecipient, amount);

        assertLe(
            _assertLiquidationCustody(beforeBalances, users.taker1),
            nominalFee,
            "liquidator earns at most the requested slice's nominal fee"
        );
        uint128 remaining = size - amount;
        assertEq(market.openInterest(), forkOpenInterest(remaining, risk.isLong));
        if (full) {
            assertForkClosed(id);
            assertGt(forkUsdcBalance(users.taker1), beforeBalances.wallet, "solvent liquidation pays the holder");
        } else {
            assertEq(market.positionOwner(id), users.taker1);
            assertEq(market.positions(id).delta.amount0(), _signedSize(remaining, risk.isLong));
            assertEq(forkUsdcBalance(users.taker1), beforeBalances.wallet);
            _assertHealthImproved(before, assertTakerSettled(market, id));
        }
    }

    function testFuzz_backstopperRestoresMaker(MakerRisk memory risk, uint128 surplus, bool atMinimum) public {
        _assertBackstop(
            _openDistressedMaker(risk, true), users.maker1, atMinimum ? 0 : boundUint128(surplus, 1, 5e6), true
        );
    }

    function testFuzz_backstopperRestoresTaker(TakerRisk memory risk, uint128 surplus, bool atMinimum) public {
        _assertBackstop(
            _openDistressedTaker(risk, true), users.taker1, atMinimum ? 0 : boundUint128(surplus, 1, 5e6), false
        );
    }

    function _assertBackstop(uint256 id, address oldHolder, uint128 surplus, bool isMaker) private {
        PositionPreview memory preview = market.previewPosition(id);
        assertTrue(preview.backstoppable, "position is eligible for backstop");
        int256 requiredEquity = _liquidationEquity(preview.value, isMaker);
        uint128 minimum = uint128(uint256(requiredEquity - preview.equity));
        // The collateral stays representable, so one atom below the minimum fails on health.
        assertGe(preview.settledMargin + int256(uint256(minimum)) - 1, 0);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        _backstop(id, minimum - 1, isMaker);

        uint128 marginIn = minimum + surplus;
        Position memory positionBefore = market.positions(id);
        PositionState memory expected = forkPositionState(id, users.backstopper, isMaker);
        expectForkDeposit(expected, users.positionRecipient, marginIn, expected.size);
        uint256 oldHolderBalance = forkUsdcBalance(oldHolder);
        OpenInterest memory interestBefore = market.openInterest();

        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(id, oldHolder, users.positionRecipient);
        _backstop(id, marginIn, isMaker);

        assertForkPositionState(forkPositionState(id, users.backstopper, isMaker), expected);
        Position memory positionAfter = market.positions(id);
        assertEq(positionAfter.delta, positionBefore.delta, "backstop preserves exposure");
        assertEq(int256(uint256(positionAfter.margin)), preview.settledMargin + int256(uint256(marginIn)));
        assertEq(forkUsdcBalance(oldHolder), oldHolderBalance, "backstop leaves the old holder's wallet unchanged");
        assertEq(market.openInterest(), interestBefore);
        PositionPreview memory restored = isMaker ? assertMakerSettled(market, id) : assertTakerSettled(market, id);
        assertEq(restored.value, preview.value, "backstop preserves position value");
        assertGe(restored.equity, requiredEquity, "equity meets the liquidation ratio before the fee");
        assertEq(restored.equity, preview.equity + int256(uint256(marginIn)), "deposit restores equity");
        assertFalse(restored.backstoppable, "backstop restores backstop health");
        if (surplus == 0) {
            assertEq(restored.liquidatable, restored.nominalLiqFee != 0, "minimum restoration reserves no fee");
        }
    }

    function _backstop(uint256 id, uint128 marginIn, bool isMaker) private {
        uint64 deadline = forkDeadline();
        vm.prank(users.backstopper);
        if (isMaker) market.backstopMaker(id, marginIn, users.positionRecipient, deadline);
        else market.backstopTaker(id, marginIn, users.positionRecipient, deadline);
    }

    function _liquidationEquity(uint256 value, bool isMaker) private view returns (int256) {
        uint24 ratio;
        if (isMaker) (, ratio,) = modules.marginRatios.makerMarginRatios();
        else (, ratio,) = modules.marginRatios.takerMarginRatios();
        return int256(value.fullMulDivUp(ratio, E6));
    }

    function _openDistressedMaker(MakerRisk memory risk, bool forBackstop) private returns (uint256 id) {
        uint256 index = bound(risk.index, 8 * Q96, 500 * Q96);
        createForkMarket(index);
        seedForkLiquidity();
        uint128 margin = boundUint128(risk.margin, 50e6, 500e6);
        uint128 inventory = uint128(uint256(margin) * bound(risk.inventoryBps, 9500, 9800) / BPS);
        OpenMakerParams memory params = centeredMakerParams(users.maker1, margin, inventory, 420);
        (, uint160 sqrtPrice,,) = market.poolState();
        (uint256 base, uint256 quote) =
            principalAmounts(params.tickLower, params.tickUpper, params.liquidity, sqrtPrice, false);
        // Normalize opening inventory across tick offsets so the same shock reaches the intended risk band.
        params.liquidity = uint128(uint256(params.liquidity).fullMulDiv(inventory, quote + base.fullMulDiv(index, Q96)));
        id = openForkMaker(params);
        assertTrue(market.previewPosition(id).meetsInitialMargin, "maker starts healthy");

        // A higher mark increases the maker's range value while the pool price stays fixed.
        uint256 shock = forBackstop ? bound(risk.shock, 8500, 10_000) : bound(risk.shock, 5500, 6400);
        moveForkIndex(index * (BPS + shock) / BPS, 1 hours);
    }

    function _openDistressedTaker(TakerRisk memory risk, bool forBackstop) private returns (uint256 id) {
        uint256 index = bound(risk.index, 8 * Q96, 500 * Q96);
        createForkMarket(index);
        seedForkLiquidity();
        uint256 notional = bound(risk.notional, 50e6, 300e6);
        uint128 size = uint128(notional.fullMulDiv(Q96, index));
        uint128 margin = uint128(notional * bound(risk.marginBps, 1200, 1300) / BPS);
        id = openForkTaker(users.taker1, margin, _signedSize(size, risk.isLong));
        assertTrue(market.previewPosition(id).meetsInitialMargin, "taker starts healthy");

        uint256 shock = forBackstop ? bound(risk.shock, 1400, 1700) : bound(risk.shock, 950, 1050);
        moveForkIndex(index * (risk.isLong ? BPS - shock : BPS + shock) / BPS, bound(risk.elapsed, 30 minutes, 6 hours));
    }

    function _liquidationAmount(uint128 size, uint16 portion, bool full) private pure returns (uint128) {
        return full ? size : uint128(uint256(size) * bound(portion, 4000, 7000) / BPS);
    }

    function _makerResidual(uint256 id, Maker memory maker) private view returns (int256) {
        (, uint160 sqrtPrice,,) = market.poolState();
        (uint256 released,) = principalAmounts(maker.tickLower, maker.tickUpper, maker.liquidity, sqrtPrice, false);
        return int256(market.positions(id).delta.amount0()) + int256(released);
    }

    function _liquidationBalances(address holder) private view returns (LiquidationBalances memory) {
        return LiquidationBalances(
            forkUsdcBalance(holder), forkUsdcBalance(address(market)), forkUsdcBalance(users.liquidationFeeRecipient)
        );
    }

    function _assertLiquidationCustody(
        LiquidationBalances memory before,
        address holder
    )
        private
        view
        returns (uint256 reward)
    {
        LiquidationBalances memory afterState = _liquidationBalances(holder);
        reward = afterState.feeRecipient - before.feeRecipient;
        uint256 payout = afterState.wallet - before.wallet;
        assertForkCustody(afterState.custody, before.custody - reward - payout);
        assertEq(market.solvencyState().badDebt, 0, "fixture liquidates without bad debt");
    }

    function _assertHealthImproved(PositionPreview memory before, PositionPreview memory afterState) private pure {
        assertEq(afterState.markPrice, before.markPrice, "health is compared at the same mark");
        assertGt(afterState.equity * int256(before.value), before.equity * int256(afterState.value));
    }

    function _signedSize(uint128 amount, bool isLong) private pure returns (int256) {
        return isLong ? int256(uint256(amount)) : -int256(uint256(amount));
    }
}
