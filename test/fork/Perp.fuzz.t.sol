// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { OpenInterest, Position, PositionPreview } from "src/libraries/Structs.sol";

import { BaseFork } from "./BaseFork.sol";

contract PerpForkFuzzTest is BaseFork {
    struct PositionState {
        address owner;
        uint256 wallet;
        uint256 custody;
        int256 size;
    }

    function testFuzz_makerOpensAndAddsLiquidity(uint128 margin, uint128 liquidity, uint128 liquidityIn) public {
        margin = boundUint128(margin, 100e6, 500e6);
        liquidity = boundUint128(liquidity, MAKER_1_LIQUIDITY / 4, MAKER_1_LIQUIDITY / 2);
        liquidityIn = boundUint128(liquidityIn, liquidity / 4, liquidity / 2);
        address holder = users.maker1;
        uint256 id = market.nextPosId();

        PositionState memory expected = _positionState(id, holder, true);
        _expectDeposit(expected, holder, margin, int256(uint256(liquidity)));
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(id, address(0), holder);
        assertEq(openForkMaker(holder, margin, liquidity), id, "maker id");
        _assertPositionState(_positionState(id, holder, true), expected);
        assertEq(market.positions(id).margin, margin, "opening maker margin");

        uint128 topUp = margin / 2;
        _expectDeposit(expected, holder, topUp, int256(uint256(liquidity + liquidityIn)));
        adjustForkMaker(holder, id, int128(topUp), int128(liquidityIn));
        _assertPositionState(_positionState(id, holder, true), expected);
        assertEq(market.positions(id).margin, margin + topUp, "adjusted maker margin");
        assertTrue(assertMakerSettled(market, id).meetsInitialMargin, "adjusted maker remains healthy");
    }

    function testFuzz_takerOpensAndReducesExposure(uint128 margin, uint128 amount, bool isLong) public {
        openForkMaker(users.maker1, MAKER_1_MARGIN, MAKER_1_LIQUIDITY);
        margin = boundUint128(margin, TAKER_1_MARGIN, 100e6);
        amount = boundUint128(amount, uint256(TAKER_1_PERP_DELTA) / 8, uint256(TAKER_1_PERP_DELTA) / 2);
        int256 size = isLong ? int256(uint256(amount)) : -int256(uint256(amount));
        address holder = users.taker1;
        uint256 id = market.nextPosId();

        PositionState memory expected = _positionState(id, holder, false);
        _expectDeposit(expected, holder, margin, size);
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(id, address(0), holder);
        assertEq(openForkTaker(holder, margin, size), id, "taker id");
        _assertPositionState(_positionState(id, holder, false), expected);
        assertEq(market.openInterest(), _openInterest(amount, isLong));

        uint128 topUp = margin / 2;
        int256 reduction = size / 2;
        _expectDeposit(expected, holder, topUp, size - reduction);
        adjustForkTaker(holder, id, int128(topUp), -reduction, true);
        _assertPositionState(_positionState(id, holder, false), expected);
        assertEq(market.openInterest(), _openInterest(amount - amount / 2, isLong));
        assertTrue(assertTakerSettled(market, id).meetsInitialMargin, "adjusted taker remains healthy");
    }

    function testFuzz_liquidatorRemovesMakerLiquidity(uint128 liquidityOut) public {
        uint256 id = openForkRiskMaker(users.maker1);
        distressForkMaker(false);
        assertTrue(market.previewPosition(id).liquidatable, "maker is eligible for liquidation");

        PositionState memory expected = _positionState(id, users.maker1, true);
        uint128 liquidity = uint128(uint256(expected.size));
        liquidityOut = boundUint128(liquidityOut, liquidity * 4 / 10, liquidity * 6 / 10);
        uint256 recipientBalance = forkUsdcBalance(users.liquidationFeeRecipient);
        vm.prank(users.liquidator);
        market.liquidateMaker(id, users.liquidationFeeRecipient, liquidityOut);

        uint256 reward = forkUsdcBalance(users.liquidationFeeRecipient) - recipientBalance;
        assertGt(reward, 0, "liquidation pays the fee recipient");
        expected.size -= int256(uint256(liquidityOut));
        expected.custody -= reward;
        _assertPositionState(_positionState(id, users.maker1, true), expected);
        assertFalse(assertMakerSettled(market, id).liquidatable, "partial liquidation restores maker health");
    }

    function testFuzz_liquidatorClosesTaker(bool isLong) public {
        seedForkLiquidity();
        uint256 id = openForkRiskTaker(users.taker1, isLong);
        distressForkTaker(isLong, false);
        PositionPreview memory preview = market.previewPosition(id);
        assertTrue(preview.liquidatable, "taker is eligible for liquidation");
        assertGt(preview.nominalLiqFee, 0, "liquidation has a fee");

        PositionState memory expected = _positionState(id, users.taker1, false);
        uint256 recipientBalance = forkUsdcBalance(users.liquidationFeeRecipient);
        uint128 size = fullTakerAmount(market, id);
        vm.expectEmit(address(market));
        emit IPerp.TakerLiquidated(id, users.liquidationFeeRecipient, size, preview.nominalLiqFee);
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(id, users.taker1, address(0));
        vm.prank(users.liquidator);
        market.liquidateTaker(id, users.liquidationFeeRecipient, size);

        PositionState memory actual = _positionState(id, users.taker1, false);
        uint256 reward = forkUsdcBalance(users.liquidationFeeRecipient) - recipientBalance;
        uint256 payout = actual.wallet - expected.wallet;
        assertEq(reward, preview.nominalLiqFee, "liquidation pays the nominal fee");
        expected.custody -= payout + reward;
        expected.wallet += payout;
        expected.owner = address(0);
        expected.size = 0;
        _assertPositionState(actual, expected);
        assertEq(market.openInterest(), OpenInterest(0, 0));
    }

    function testFuzz_backstopperRestoresMaker(uint128 marginIn) public {
        uint256 id = openForkRiskMaker(users.maker1);
        distressForkMaker(true);
        marginIn = boundUint128(marginIn, BACKSTOP_MARGIN / 2, BACKSTOP_MARGIN);
        _assertBackstop(id, users.maker1, marginIn, true);
    }

    function testFuzz_backstopperRestoresTaker(uint128 marginIn, bool isLong) public {
        seedForkLiquidity();
        uint256 id = openForkRiskTaker(users.taker1, isLong);
        distressForkTaker(isLong, true);
        marginIn = boundUint128(marginIn, TAKER_1_MARGIN / 2, TAKER_1_MARGIN);
        _assertBackstop(id, users.taker1, marginIn, false);
    }

    function _assertBackstop(uint256 id, address oldHolder, uint128 marginIn, bool isMaker) private {
        PositionPreview memory preview = market.previewPosition(id);
        assertTrue(preview.backstoppable, "position is eligible for backstop");
        Position memory positionBefore = market.positions(id);
        PositionState memory expected = _positionState(id, users.backstopper, isMaker);
        _expectDeposit(expected, users.positionRecipient, marginIn, expected.size);
        uint256 oldHolderBalance = forkUsdcBalance(oldHolder);
        uint64 deadline = forkDeadline();

        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(id, oldHolder, users.positionRecipient);
        vm.prank(users.backstopper);
        if (isMaker) market.backstopMaker(id, marginIn, users.positionRecipient, deadline);
        else market.backstopTaker(id, marginIn, users.positionRecipient, deadline);

        _assertPositionState(_positionState(id, users.backstopper, isMaker), expected);
        Position memory positionAfter = market.positions(id);
        assertEq(positionAfter.delta, positionBefore.delta, "backstop preserves exposure");
        assertEq(int256(uint256(positionAfter.margin)), preview.settledMargin + int256(uint256(marginIn)));
        assertEq(forkUsdcBalance(oldHolder), oldHolderBalance, "backstop leaves the old holder's wallet unchanged");
        PositionPreview memory restored = isMaker ? assertMakerSettled(market, id) : assertTakerSettled(market, id);
        assertFalse(restored.liquidatable, "backstop restores liquidation health");
        assertFalse(restored.backstoppable, "backstop restores backstop health");
    }

    function _positionState(uint256 id, address holder, bool isMaker) private view returns (PositionState memory) {
        return PositionState({
            owner: market.positionOwner(id),
            wallet: forkUsdcBalance(holder),
            custody: forkUsdcBalance(address(market)),
            size: isMaker ? int256(uint256(market.makerDetails(id).liquidity)) : market.positions(id).delta.amount0()
        });
    }

    function _expectDeposit(PositionState memory expected, address holder, uint256 amount, int256 size) private pure {
        expected.owner = holder;
        expected.wallet -= amount;
        expected.custody += amount;
        expected.size = size;
    }

    function _assertPositionState(PositionState memory actual, PositionState memory expected) private view {
        assertEq(actual.owner, expected.owner, "position owner");
        assertEq(actual.wallet, expected.wallet, "holder USDC balance");
        assertEq(actual.size, expected.size, "position size");
        assertForkCustody(actual.custody, expected.custody);
    }

    function _openInterest(uint128 amount, bool isLong) private pure returns (OpenInterest memory) {
        return isLong ? OpenInterest(amount, 0) : OpenInterest(0, amount);
    }
}
