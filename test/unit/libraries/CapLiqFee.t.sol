// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";

/// @dev Maker/taker liquidations and previewPosition cap the nominal keeper reward at available equity.
/// The shared fee-cap boundaries live here; entry-point tests cover their own payouts.
contract CapLiqFeeTest is Test {
    // Happy paths

    function test_capLiqFee_NegativeEquityPaysZero() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, -1), 0);
        assertEq(PerpLogic.capLiqFee(50e6, type(int256).min), 0);
    }

    function test_capLiqFee_ZeroEquityPaysZero() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, 0), 0);
        assertEq(PerpLogic.capLiqFee(0, 0), 0);
    }

    function test_capLiqFee_EquityBelowNominalPaysEquity() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, 50e6 - 1), 50e6 - 1);
        assertEq(PerpLogic.capLiqFee(50e6, 1), 1);
    }

    function test_capLiqFee_SufficientEquityPaysNominal() public pure {
        assertEq(PerpLogic.capLiqFee(50e6, 50e6), 50e6);
        assertEq(PerpLogic.capLiqFee(50e6, 50e6 + 1), 50e6);
        assertEq(PerpLogic.capLiqFee(0, 80e6), 0);
    }
}
