// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {BaseFuzz} from "../BaseFuzz.sol";
import {ClaimSurplusBaseTest} from "../../utils/ClaimSurplusBaseTest.sol";

contract ClaimSurplusFuzzTest is BaseFuzz, ClaimSurplusBaseTest {
    function setUp() public override(Base, ClaimSurplusBaseTest) {
        ClaimSurplusBaseTest.setUp();
    }

    function testFuzz_claimSurplus(uint256 amount) public {
        amount = bound(amount, 1, 1_000_000e6);
        assertClaim(amount);
    }
}
