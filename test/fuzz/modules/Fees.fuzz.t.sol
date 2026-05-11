// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Fees} from "../../../src/modules/Fees.sol";

contract FeesFuzzTest is Test {
    Fees internal fees;

    function setUp() public {
        fees = new Fees();
    }

    function testFuzz_fees_returnsConstants(uint8 _seed) public view {
        _seed; // not used; ensures fuzzer treats this as a fuzz target
        (uint24 cFee, uint24 insFee, uint24 lpFee) = fees.fees();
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
