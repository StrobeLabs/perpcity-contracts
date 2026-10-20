// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";

contract CapLiqFeeTest is Test {
    function test_capLiqFee_NegativeEquityPaysZero() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, -1), 0);
        assertEq(PerpLogic.capLiqFee(50e6, type(int256).min), 0);
    }

    function test_capLiqFee_ZeroEquityPaysZero() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, 0), 0);
        assertEq(PerpLogic.capLiqFee(0, 0), 0);
    }

    function test_capLiqFee_EquityBelowNominalPaysEquity() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, 30e6), 30e6);
        assertEq(PerpLogic.capLiqFee(50e6, 1), 1);
    }

    function test_capLiqFee_SufficientEquityPaysNominal() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, 50e6), 50e6);
        assertEq(PerpLogic.capLiqFee(50e6, 80e6), 50e6);
        assertEq(PerpLogic.capLiqFee(0, 80e6), 0);
    }
}
