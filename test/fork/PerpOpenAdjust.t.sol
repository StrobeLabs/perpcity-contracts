// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6 } from "src/libraries/Constants.sol";
import { Position, PricePair } from "src/libraries/Structs.sol";

import { BaseFork } from "./BaseFork.sol";

contract PerpForkOpenAdjustTest is BaseFork {
    using FixedPointMathLib for uint256;
    using FixedPointMathLib for int256;

    function setUp() public override {
        super.setUp();
        createForkMarket(INITIAL_INDEX);
    }

    function testFuzz_makerOpensAndAddsLiquidity(uint128 margin, uint128 liquidity, uint128 liquidityIn) public {
        margin = boundUint128(margin, 100e6, 500e6);
        liquidity = boundUint128(liquidity, MAKER_1_LIQUIDITY / 4, MAKER_1_LIQUIDITY / 2);
        liquidityIn = boundUint128(liquidityIn, liquidity / 4, liquidity / 2);
        address holder = users.maker1;
        uint256 id = market.nextPosId();

        PositionState memory expected = forkPositionState(id, holder, true);
        expectForkDeposit(expected, holder, margin, int256(uint256(liquidity)));
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(id, address(0), holder);
        assertEq(openForkMaker(holder, margin, liquidity), id, "maker id");
        assertForkPositionState(forkPositionState(id, holder, true), expected);
        assertEq(market.positions(id).margin, margin, "opening maker margin");

        uint128 topUp = margin / 2;
        expectForkDeposit(expected, holder, topUp, int256(uint256(liquidity + liquidityIn)));
        adjustForkMaker(holder, id, int128(topUp), int128(liquidityIn));
        assertForkPositionState(forkPositionState(id, holder, true), expected);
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

        PositionState memory expected = forkPositionState(id, holder, false);
        expectForkDeposit(expected, holder, margin, size);
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(id, address(0), holder);
        assertEq(openForkTaker(holder, margin, size), id, "taker id");
        assertForkPositionState(forkPositionState(id, holder, false), expected);
        assertEq(market.openInterest(), forkOpenInterest(amount, isLong));

        uint128 topUp = margin / 2;
        int256 reduction = size / 2;
        expectForkDeposit(expected, holder, topUp, size - reduction);
        adjustForkTaker(holder, id, int128(topUp), -reduction, true);
        assertForkPositionState(forkPositionState(id, holder, false), expected);
        assertEq(market.openInterest(), forkOpenInterest(amount - amount / 2, isLong));
        assertTrue(assertTakerSettled(market, id).meetsInitialMargin, "adjusted taker remains healthy");
    }

    function test_takerOpenDebitsDeployedSwapFees() public {
        uint256 makerId = seedForkLiquidity();
        (int24 startingTick,, uint256 price, uint128 liquidity) = market.poolState();
        Position memory taker = market.positions(openForkTaker(users.taker1, TAKER_1_MARGIN, TAKER_1_PERP_DELTA));
        (int24 endingTick,,,) = market.poolState();
        assertGe(endingTick, startingTick);
        assertLt(endingTick, market.makerDetails(makerId).tickUpper, "trade stays within the seeded range");

        // The fixture trades in the opening block, so both EMAs still equal the initial index.
        PricePair memory emas = PricePair(uint128(INITIAL_INDEX), uint128(INITIAL_INDEX));
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) =
            modules.fees.fees(liquidity, PricePair(uint128(price), uint128(INITIAL_INDEX)), emas);
        uint256 volume = int256(taker.delta.amount1()).abs();
        uint256 expectedFee = volume.fullMulDivUp(creatorFee, E6) + volume.fullMulDivUp(insuranceFee, E6)
            + volume.fullMulDivUp(lpFee, E6) + volume.fullMulDivUp(market.protocolFee(), E6);
        assertGt(expectedFee, 0, "fixture pays swap fees");
        assertEq(taker.margin, TAKER_1_MARGIN - expectedFee, "opening margin reflects the deployed fee quote");
    }
}
