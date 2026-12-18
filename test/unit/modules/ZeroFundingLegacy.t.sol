// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ZeroFundingLegacy, LegacyPricePair} from "../../../src/modules/legacy/ZeroFundingLegacy.sol";

/// @title ZeroFundingLegacyTest
/// @notice Pins the ABI this module must keep to be safe on the LIVE markets.
///
/// The failure this guards against is not "funding is wrong", it is "the
/// market is bricked": the deployed `PerpLogic.accrue` calls the funding
/// module on every open, adjust, close and liquidation, so a module that does
/// not answer the deployed selector reverts every interaction with that market
/// until another module swap. These tests fail loudly if the signature ever
/// drifts away from the deployed one.
contract ZeroFundingLegacyTest is Test {
    /// @dev `funding((uint128,uint128),(uint128,uint128))` - what the DEPLOYED
    ///      v0.1.0 Perp calls. Hard-coded rather than derived so that changing
    ///      the Solidity signature cannot quietly move it.
    bytes4 internal constant DEPLOYED_FUNDING_SELECTOR = 0x87415bfc;

    /// @dev `funding((uint128,uint128),(uint128,uint128),uint256)` - HEAD's
    ///      three-argument form. Must NOT be what this module exposes.
    bytes4 internal constant HEAD_FUNDING_SELECTOR = 0x0a0185c6;

    ZeroFundingLegacy internal module;

    function setUp() public {
        module = new ZeroFundingLegacy();
    }

    function test_selectorMatchesDeployedInterface() public pure {
        assertEq(
            ZeroFundingLegacy.funding.selector,
            DEPLOYED_FUNDING_SELECTOR,
            "selector drifted from the deployed v0.1.0 IFunding - swapping this in would brick the market"
        );
        assertTrue(
            ZeroFundingLegacy.funding.selector != HEAD_FUNDING_SELECTOR,
            "module exposes HEAD's 3-arg form, which the live markets do not call"
        );
    }

    /// @dev Calls through raw calldata built exactly as the deployed Perp
    ///      encodes it, rather than through the typed binding, so the test
    ///      exercises the wire format the live market actually sends.
    function test_deployedCalldataReturnsZero() public view {
        // A deliberately wide ema spread: the uncapped module live on mainnet
        // would turn this into a large funding rate.
        bytes memory callData = abi.encodeWithSelector(
            DEPLOYED_FUNDING_SELECTOR,
            uint128(1_234e18), // spots.ammPrice
            uint128(1_000e18), // spots.index
            uint128(2_345e18), // emas.ammPrice
            uint128(1_000e18) // emas.index
        );
        (bool ok, bytes memory ret) = address(module).staticcall(callData);

        assertTrue(ok, "deployed-shaped call reverted - this module is not a safe swap");
        assertEq(abi.decode(ret, (int88)), int88(0), "funding must be zero regardless of the spread");
    }

    function testFuzz_alwaysZero(uint128 spotAmm, uint128 spotIndex, uint128 emaAmm, uint128 emaIndex) public view {
        int88 f = module.funding(LegacyPricePair(spotAmm, spotIndex), LegacyPricePair(emaAmm, emaIndex));
        assertEq(f, int88(0), "funding must be zero for every price pair");
    }
}
