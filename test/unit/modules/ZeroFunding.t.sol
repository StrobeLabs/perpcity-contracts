// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { IFunding } from "src/interfaces/modules/IFunding.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { ZeroFunding } from "src/modules/ZeroFunding.sol";

contract ZeroFundingTest is Test {
    /// @dev `funding((uint128,uint128),(uint128,uint128),uint256)`, what the deployed v1.0.0 Perp calls. Hard-coded so
    /// a signature change cannot quietly move it: a module without this selector reverts every accrual.
    bytes4 internal constant V1_FUNDING_SELECTOR = 0x0a0185c6;

    ZeroFunding internal module;

    function setUp() public {
        module = new ZeroFunding();
    }

    function test_selector_MatchesDeployedV1() public pure {
        assertEq(IFunding.funding.selector, V1_FUNDING_SELECTOR);
    }

    function testFuzz_funding_IsAlwaysZero(
        PricePair memory spots,
        PricePair memory emas,
        uint256 markPrice
    )
        public
        view
    {
        assertEq(module.funding(spots, emas, markPrice), 0);
    }

    function test_funding_AnswersTheRawV1Calldata() public view {
        bytes memory data = abi.encodeWithSelector(
            V1_FUNDING_SELECTOR,
            uint128(1 << 96),
            uint128(2 << 96),
            uint128(3 << 96),
            uint128(4 << 96),
            uint256(5 << 96)
        );
        (bool ok, bytes memory result) = address(module).staticcall(data);
        assertTrue(ok, "deployed calldata is answered");
        assertEq(abi.decode(result, (int88)), 0);
    }
}
