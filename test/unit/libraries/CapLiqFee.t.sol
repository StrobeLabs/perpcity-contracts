// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Base } from "../../Base.sol";

/// @dev Maker/taker liquidations and previewPosition cap the nominal keeper reward at available equity.
/// The shared fee-cap boundaries live here; entry-point tests cover their own payouts.
contract CapLiqFeeTest is Base {
    // Happy paths

    function test_capLiqFee_NegativeEquityPaysZero() public view {
        assertEq(perp.capLiqFee(50e6, -1), 0);
        assertEq(perp.capLiqFee(50e6, type(int256).min), 0);
    }

    function test_capLiqFee_ZeroEquityPaysZero() public view {
        assertEq(perp.capLiqFee(50e6, 0), 0);
        assertEq(perp.capLiqFee(0, 0), 0);
    }

    function test_capLiqFee_EquityBelowNominalPaysEquity() public view {
        assertEq(perp.capLiqFee(50e6, 50e6 - 1), 50e6 - 1);
        assertEq(perp.capLiqFee(50e6, 1), 1);
    }

    function test_capLiqFee_SufficientEquityPaysNominal() public view {
        assertEq(perp.capLiqFee(50e6, 50e6), 50e6);
        assertEq(perp.capLiqFee(50e6, 50e6 + 1), 50e6);
        assertEq(perp.capLiqFee(0, 80e6), 0);
    }
}
