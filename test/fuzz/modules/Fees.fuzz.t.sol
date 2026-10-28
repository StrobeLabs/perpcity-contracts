// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { E6, MAX_PROTOCOL_FEE, WAD } from "src/libraries/Constants.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";

import { Defaults } from "../../utils/Defaults.sol";

contract FeesFuzzTest is Defaults {
    /// @dev AMM prices are X96-scaled and pool-bounded to [1e-6 * 2^96, 1e6 * 2^96], roughly [7.9e22, 7.9e34].
    uint128 internal constant MIN_PRICE = 7.9e22;
    uint128 internal constant MAX_PRICE = 7.9e34;

    Fees internal fees;

    function setUp() public {
        createUsers();
        fees = deployDynamicFees();
    }

    // Reverts

    function testFuzz_setSwapFees_Reverts_SwapFeesTooHigh(uint24 cFee, uint24 insFee) public {
        uint256 maxLpFee = uint256(LP_FEE) * MAX_FEE_MULTIPLIER / E6;
        uint256 maxModuleFee = E6 - MAX_PROTOCOL_FEE;
        cFee = uint24(bound(cFee, 0, maxModuleFee));
        insFee = uint24(bound(insFee, maxModuleFee - maxLpFee < cFee ? 0 : maxModuleFee - maxLpFee - cFee + 1, E6));

        vm.expectRevert(Fees.SwapFeesTooHigh.selector);
        vm.prank(users.owner);
        fees.setSwapFees(cFee, insFee);
    }

    // Happy paths

    /// @dev With no volatility, the fee starts at startFee, decays toward targetFee, and hits the midpoint at
    /// liquidity == liquidityDecay.
    function testFuzz_fees_LpFeeFollowsLiquidityDecay(uint128 liquidity, uint128 price) public view {
        price = uint128(bound(price, MIN_PRICE, MAX_PRICE));

        uint24 lpFee = _lpFee(liquidity, price, price);
        assertLe(lpFee, LP_FEE, "fee above start fee");
        assertGe(lpFee, TARGET_LP_FEE, "fee below target fee");

        assertEq(_lpFee(0, price, price), LP_FEE, "fee at zero liquidity");
        assertEq(
            _lpFee(LIQUIDITY_DECAY, price, price),
            TARGET_LP_FEE + (LP_FEE - TARGET_LP_FEE) / 2,
            "fee at the decay midpoint"
        );
    }

    function testFuzz_fees_LpFeeDecreasesWithLiquidity(uint128 liqA, uint128 liqB, uint128 price) public view {
        price = uint128(bound(price, MIN_PRICE, MAX_PRICE));
        if (liqA > liqB) (liqA, liqB) = (liqB, liqA);
        assertGe(_lpFee(liqA, price, price), _lpFee(liqB, price, price), "fee increased with liquidity");
    }

    function testFuzz_fees_LpFeeIncreasesWithVolatility(uint128 liquidity, uint128 spot, uint128 ema) public view {
        spot = uint128(bound(spot, MIN_PRICE, MAX_PRICE));
        ema = uint128(bound(ema, MIN_PRICE, MAX_PRICE));
        assertGe(_lpFee(liquidity, spot, ema), _lpFee(liquidity, ema, ema), "volatility lowered the fee");
    }

    function testFuzz_fees_LpFeeNeverExceedsCap(uint128 liquidity, uint128 spot, uint128 ema) public view {
        spot = uint128(bound(spot, MIN_PRICE, MAX_PRICE));
        ema = uint128(bound(ema, MIN_PRICE, MAX_PRICE));
        uint256 baseFee = _lpFee(liquidity, ema, ema);
        uint256 maxFee = baseFee * MAX_FEE_MULTIPLIER / E6;
        uint24 lpFee = _lpFee(liquidity, spot, ema);
        assertLe(lpFee, maxFee, "fee above the volatility cap");
        assertLe(uint256(C_FEE) + INS_FEE + lpFee + MAX_PROTOCOL_FEE, E6, "aggregate swap fee above 100%");
    }

    function testFuzz_utilFees_MatchesCurveAndSidesAreIndependent(uint256 longUtil, uint256 shortUtil) public view {
        (uint64 longFee, uint64 shortFee) = fees.utilFees(longUtil, shortUtil);
        assertEq(longFee, _expectedUtilFee(longUtil), "incorrect long fee");
        assertEq(shortFee, _expectedUtilFee(shortUtil), "incorrect short fee");
    }

    function testFuzz_utilFees_MonotonicallyIncreases(uint256 utilA, uint256 utilB) public view {
        utilA = bound(utilA, 0, E6);
        utilB = bound(utilB, 0, E6);
        if (utilA > utilB) (utilA, utilB) = (utilB, utilA);

        (uint64 feeA, uint64 feeB) = fees.utilFees(utilA, utilB);
        assertLe(feeA, feeB, "utilization fee decreased");
        assertLe(feeB, WAD, "utilization fee above 100%");
    }

    // Helpers

    function _lpFee(uint128 liquidity, uint128 spot, uint128 ema) internal view returns (uint24 lpFee) {
        (,, lpFee) = fees.fees(liquidity, PricePair(spot, 0), PricePair(ema, 0));
    }

    /// @dev The two-slope curve at an E6 utilization, clamped to 100% and scaled to WAD.
    function _expectedUtilFee(uint256 utilization) internal pure returns (uint256) {
        utilization = (utilization > E6 ? E6 : utilization) * WAD / E6;
        if (utilization <= TARGET_UTILIZATION) return utilization * SLOPE_BEFORE_TARGET / WAD;
        return
            TARGET_UTILIZATION * SLOPE_BEFORE_TARGET / WAD + (utilization - TARGET_UTILIZATION) * SLOPE_AFTER_TARGET
                / WAD;
    }
}
