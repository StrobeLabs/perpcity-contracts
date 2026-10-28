// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Base } from "./../../Base.sol";
import { UtilizationPrecisionBase } from "./../../utils/UtilizationPrecisionBase.sol";
import { BaseFuzz } from "./../BaseFuzz.sol";

contract UtilizationPrecisionFuzzTest is BaseFuzz, UtilizationPrecisionBase {
    function setUp() public override(Base, UtilizationPrecisionBase) {
        UtilizationPrecisionBase.setUp();
    }

    // Happy paths

    function testFuzz_touch_BucketsFollowTheRule(uint256 longSize, uint256 shortSize, uint256 bound_) public {
        _maker();
        _taker(int256(bound(longSize, 1, 0.5e6)));
        _taker(-int256(bound(shortSize, 1, 0.5e6)));
        _assertBuckets();
        vm.prank(users.owner);
        band.setPriceImpactBound(bound(bound_, 0.0005e18, WIDE_BAND));
        perp.touch();
        _assertBuckets();
    }
}
