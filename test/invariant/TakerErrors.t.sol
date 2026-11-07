// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { CustomRevert } from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import { Test } from "forge-std/Test.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { Errors } from "src/libraries/Errors.sol";
import { AdjustTakerParams } from "src/libraries/Structs.sol";
import { EchidnaTester } from "./EchidnaTester.sol";

contract TakerErrorHarness is EchidnaTester {
    /// @notice Checks a simulated adjustment failure against the allowed errors.
    function observeFailure(int128 oldBase, int256 delta, bytes memory reason) external {
        AdjustTakerParams memory p;
        p.perpDelta = delta;
        _adjustTakerPostconditions(false, reason, p, oldBase);
    }

    /// @notice Returns the market used by the tests.
    function market() external view returns (IPerp) {
        return IPerp(address(perp));
    }
}

contract TakerErrorsTest is Test {
    struct Case {
        int128 oldBase;
        int256 delta;
        bool capacityAllowed;
    }

    TakerErrorHarness internal harness;

    /// @notice Deploys the invariant test harness.
    function setUp() public {
        harness = new TakerErrorHarness();
    }

    /// @notice Checks when long and short capacity errors are allowed, directly and inside V4 wrappers.
    function test_capacityErrorsDependOnEffectiveDirection() public {
        Case[15] memory cases = [
            Case(100, 0, false),
            Case(100, -40, false),
            Case(100, -100, false),
            Case(-100, 0, false),
            Case(-100, 40, false),
            Case(-100, 100, false),
            Case(0, 0, false),
            Case(100, 40, true),
            Case(-100, -40, true),
            Case(100, -140, true),
            Case(-100, 140, true),
            Case(0, 40, true),
            Case(0, -40, true),
            Case(type(int128).min, -int256(type(int128).min), false),
            Case(type(int128).max, -int256(type(int128).max), false)
        ];
        bytes4[2] memory selectors =
            [Errors.LongCloseCapacityExceeded.selector, Errors.ShortCloseCapacityExceeded.selector];
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < cases.length; ++i) {
            for (uint256 j; j < selectors.length; ++j) {
                for (uint256 depth; depth <= 2; depth += 2) {
                    harness.observeFailure(cases[i].oldBase, cases[i].delta, _wrapped(selectors[j], depth));
                    assertEq(harness.echidna_noUnexpectedRevert(), cases[i].capacityAllowed);
                    assertEq(harness.unexpectedSelector(), cases[i].capacityAllowed ? bytes4(0) : selectors[j]);
                    assertTrue(vm.revertToState(snapshot));
                }
            }
        }
    }

    /// @notice Checks that reductions still allow price-impact, fill, equity and reduce-only errors.
    function test_otherAdjustmentFailuresRemainAllowed() public {
        bytes4[4] memory selectors = [
            Errors.PriceImpactTooHigh.selector,
            Errors.InsufficientLiquidityToFill.selector,
            Errors.NegativeEquity.selector,
            Errors.ReduceOnlyViolated.selector
        ];
        for (uint256 i; i < selectors.length; ++i) {
            harness.observeFailure(100, -40, _wrapped(selectors[i], 2));
            assertTrue(harness.echidna_noUnexpectedRevert());
            assertEq(harness.unexpectedSelector(), bytes4(0));
        }
    }

    /// @notice Checks that allowed calls preserve the failure flag and a new unexpected error replaces the selector.
    function test_allowedFailuresAndSuccessDoNotClearViolation() public {
        harness.observeFailure(100, 0, _wrapped(Errors.LongCloseCapacityExceeded.selector, 2));
        harness.observeFailure(100, -40, abi.encodeWithSelector(Errors.PriceImpactTooHigh.selector));
        uint256 insuranceBefore = harness.market().feeFund().insurance;
        harness.donate(1);
        assertEq(harness.market().feeFund().insurance, insuranceBefore + 1, "donation must succeed");
        assertFalse(harness.echidna_noUnexpectedRevert());
        assertEq(harness.unexpectedSelector(), Errors.LongCloseCapacityExceeded.selector);

        bytes4 unknown = bytes4(keccak256("UnknownError()"));
        harness.observeFailure(100, -40, abi.encodeWithSelector(unknown));
        assertFalse(harness.echidna_noUnexpectedRevert());
        assertEq(harness.unexpectedSelector(), unknown);
    }

    /// @notice Checks that a forced close rejects capacity errors after the handler touches the market.
    function test_handlerClassifiesForcedCloseAfterTouch() public {
        IPerp market = _book();
        vm.warp(block.timestamp + 1);
        vm.mockCallRevert(
            address(market),
            abi.encodeWithSelector(IPerp.adjustTaker.selector),
            _wrapped(Errors.ShortCloseCapacityExceeded.selector, 2)
        );
        // Seed 16 selects the long at index 1 of 3 and replaces the requested increase with a full close.
        harness.adjustTaker(16, 0, type(int256).max, false);
        assertFalse(harness.echidna_noUnexpectedRevert());
        assertEq(harness.unexpectedSelector(), Errors.ShortCloseCapacityExceeded.selector);
        assertEq(market.rates().lastTouch, block.timestamp, "pre-touch must execute before the failed action");
        assertEq(market.positions(2).delta.amount0(), 100_000, "failed adjustment rolled back");
        assertTrue(harness.echidna_physicalCapacityGeqOi());
        assertTrue(harness.echidna_oiMatchesPositions());
        vm.clearMockedCalls();
    }

    /// @notice Checks that the handler can reduce a long, add margin and close it.
    function test_handlerLongReductionMarginAndClose() public {
        _successfulAdjustments(false);
    }

    /// @notice Checks that the handler can reduce a short, add margin and close it.
    function test_handlerShortReductionMarginAndClose() public {
        _successfulAdjustments(true);
    }

    function _successfulAdjustments(bool shortSide) private {
        IPerp market = _book();
        uint256 seed = shortSide ? 2 : 1;
        uint256 id = seed + 1;
        harness.adjustTaker(seed, 0, shortSide ? int256(50_000) : -int256(50_000), false);
        assertTrue(harness.echidna_noUnexpectedRevert(), "reduction rejected unexpectedly");
        assertEq(market.positions(id).delta.amount0(), shortSide ? -int256(50_000) : int256(50_000));
        uint256 margin = market.positions(id).margin;
        harness.adjustTaker(seed, 1e6, 0, false);
        assertTrue(harness.echidna_noUnexpectedRevert(), "margin-only adjustment rejected unexpectedly");
        assertEq(market.positions(id).margin, margin + 1e6);

        vm.warp(block.timestamp + 1);
        harness.adjustTaker(shortSide ? 8 : 16, 0, type(int256).max, false);
        assertTrue(harness.echidna_noUnexpectedRevert(), "exact close rejected unexpectedly");
        assertEq(market.positionOwner(id), address(0));
        assertTrue(harness.echidna_physicalCapacityGeqOi());
        assertTrue(harness.echidna_oiMatchesPositions());
        assertTrue(harness.echidna_accountingFlowsMatch());
        assertTrue(harness.echidna_usdcConserved());
    }

    function _book() private returns (IPerp market) {
        harness.openMaker(0, 50_000e6, 500_000_000, 0, 0, 0);
        harness.openTaker(1, 100e6, 100_000);
        harness.openTaker(2, 100e6, -100_000);
        market = harness.market();
        assertEq(market.nextPosId(), 4);
        assertEq(market.positions(2).delta.amount0(), 100_000);
        assertEq(market.positions(3).delta.amount0(), -100_000);
        assertTrue(harness.echidna_physicalCapacityGeqOi());
        assertTrue(harness.echidna_oiMatchesPositions());
    }

    function _wrapped(bytes4 selector, uint256 depth) private pure returns (bytes memory reason) {
        reason = abi.encodeWithSelector(selector);
        for (uint256 i; i < depth; ++i) {
            reason = abi.encodeWithSelector(
                CustomRevert.WrappedError.selector, address(1), IPerp.adjustTaker.selector, reason, bytes("")
            );
        }
    }
}
