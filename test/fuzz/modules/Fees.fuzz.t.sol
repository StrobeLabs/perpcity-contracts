// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Fees} from "../../mocks/Fees.sol";
import {Fees as DynamicFees} from "../../../src/modules/Fees.sol";
import {PricePair} from "../../../src/libraries/Structs.sol";
import {E6, WAD} from "../../../src/libraries/Constants.sol";

contract FeesFuzzTest is Test {
    Fees internal fees;

    function setUp() public {
        fees = new Fees();
    }

    function testFuzz_fees_returnsConstants(uint128 liquidity, uint128 spot, uint128 ema) public view {
        (uint24 cFee, uint24 insFee, uint24 lpFee) = fees.fees(liquidity, PricePair(spot, 0), PricePair(ema, 0));
        assertEq(cFee, fees.CREATOR_FEE());
        assertEq(insFee, fees.INSURANCE_FEE());
        assertEq(lpFee, fees.LP_FEE());
    }

    function testFuzz_utilFees_independentOfUtilization(uint256 longUtil, uint256 shortUtil) public view {
        (uint64 longFee, uint64 shortFee) = fees.utilFees(longUtil, shortUtil);
        assertEq(longFee, fees.UTIL_FEE_PER_DAY(), "long util fee changed");
        assertEq(shortFee, fees.UTIL_FEE_PER_DAY(), "short util fee changed");
    }

    function testFuzz_liqFee_constant(uint8 _seed) public view {
        _seed;
        assertEq(fees.liqFee(), fees.LIQ_FEE());
    }

    function testFuzz_fees_documentedValues(uint8 _seed) public view {
        _seed;
        assertEq(fees.CREATOR_FEE(), 0.0001e6, "creator fee drift");
        assertEq(fees.INSURANCE_FEE(), 0.001e6, "insurance fee drift");
        assertEq(fees.LP_FEE(), 0.01e6, "lp fee drift");
        assertEq(fees.LIQ_FEE(), 0.01e6, "liq fee drift");
        assertEq(fees.UTIL_FEE_PER_DAY(), 0.01e18, "util fee drift");
    }
}

contract DynamicFeesFuzzTest is Test {
    uint24 internal constant C_FEE = 0.0001e6;
    uint24 internal constant INS_FEE = 0.001e6;
    uint24 internal constant START_FEE = 0.01e6;
    uint24 internal constant TARGET_FEE = 0.0001e6;
    uint128 internal constant LIQUIDITY_DECAY = 15_000_000;
    uint24 internal constant VOLATILITY_SCALER = 0.2e6;
    uint24 internal constant MAX_FEE_MULTIPLIER = 2e6;

    /// @dev AMM prices are X96-scaled and pool-bounded to [1e-6 * 2^96, 1e6 * 2^96], roughly [7.9e22, 7.9e34].
    uint128 internal constant MIN_PRICE = 7.9e22;
    uint128 internal constant MAX_PRICE = 7.9e34;

    DynamicFees internal fees;

    function setUp() public {
        fees = new DynamicFees(
            address(this),
            C_FEE,
            INS_FEE,
            DynamicFees.LpFeeConfig(START_FEE, TARGET_FEE, LIQUIDITY_DECAY, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER),
            0.01e18,
            0.01e18,
            0.01e6
        );
    }

    function _lpFee(uint128 liquidity, uint128 spot, uint128 ema) internal view returns (uint24 lpFee) {
        (,, lpFee) = fees.fees(liquidity, PricePair(spot, 0), PricePair(ema, 0));
    }

    /// @dev With no volatility, the fee starts at startFee, decays toward targetFee, and hits the midpoint at
    /// liquidity == liquidityDecay.
    function testFuzz_lpFee_liquidityDecay(uint128 liquidity, uint128 price) public view {
        price = uint128(bound(price, MIN_PRICE, MAX_PRICE));

        uint24 lpFee = _lpFee(liquidity, price, price);
        assertLe(lpFee, START_FEE, "fee above start fee");
        assertGe(lpFee, TARGET_FEE, "fee below target fee");

        assertEq(_lpFee(0, price, price), START_FEE, "fee at zero liquidity");
        assertEq(
            _lpFee(LIQUIDITY_DECAY, price, price),
            TARGET_FEE + (START_FEE - TARGET_FEE) / 2,
            "fee at the decay midpoint"
        );
    }

    function testFuzz_lpFee_decreasesWithLiquidity(uint128 liqA, uint128 liqB, uint128 price) public view {
        price = uint128(bound(price, MIN_PRICE, MAX_PRICE));
        if (liqA > liqB) (liqA, liqB) = (liqB, liqA);
        assertGe(_lpFee(liqA, price, price), _lpFee(liqB, price, price), "fee increased with liquidity");
    }

    function testFuzz_lpFee_increasesWithVolatility(uint128 liquidity, uint128 spot, uint128 ema) public view {
        spot = uint128(bound(spot, MIN_PRICE, MAX_PRICE));
        ema = uint128(bound(ema, MIN_PRICE, MAX_PRICE));
        assertGe(_lpFee(liquidity, spot, ema), _lpFee(liquidity, ema, ema), "volatility lowered the fee");
    }

    function testFuzz_lpFee_neverExceedsCap(uint128 liquidity, uint128 spot, uint128 ema) public view {
        spot = uint128(bound(spot, MIN_PRICE, MAX_PRICE));
        ema = uint128(bound(ema, MIN_PRICE, MAX_PRICE));
        uint256 baseFee = _lpFee(liquidity, ema, ema);
        uint256 maxFee = baseFee * MAX_FEE_MULTIPLIER / E6;
        uint24 lpFee = _lpFee(liquidity, spot, ema);
        assertLe(lpFee, maxFee, "fee above the volatility cap");
        assertLe(uint256(C_FEE) + INS_FEE + lpFee, E6, "total swap fee above 100%");
    }

    function testFuzz_setSwapFees_revertsAboveBound(uint24 cFee, uint24 insFee) public {
        uint256 maxLpFee = uint256(START_FEE) * MAX_FEE_MULTIPLIER / E6;
        cFee = uint24(bound(cFee, 0, E6));
        insFee = uint24(bound(insFee, E6 - maxLpFee < cFee ? 0 : E6 - maxLpFee - cFee + 1, E6));

        vm.expectRevert(DynamicFees.SwapFeesTooHigh.selector);
        fees.setSwapFees(cFee, insFee);
    }

    function testFuzz_setUtilFees_revertsAbove100Percent(uint64 longFee, uint64 shortFee) public {
        longFee = uint64(bound(longFee, WAD + 1, type(uint64).max));
        shortFee = uint64(bound(shortFee, 0, WAD));

        vm.expectRevert(DynamicFees.UtilFeeTooHigh.selector);
        fees.setUtilFees(longFee, shortFee);

        (uint64 longAfter, uint64 shortAfter) = fees.utilFees(0, 0);
        assertEq(longAfter, 0.01e18, "long util fee changed after revert");
        assertEq(shortAfter, 0.01e18, "short util fee changed after revert");
    }
}
