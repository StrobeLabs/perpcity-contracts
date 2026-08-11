// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {PerpStorage, SwapResult} from "../../../src/libraries/Structs.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Minimal harness exposing the internal `PerpLogic.removeSwapFeesFromMargin` over a controllable
/// `PerpStorage`, so the `totalMargin` subtraction can be exercised at the boundary where accrued
/// funding / prior fees have already driven the tracked active-margin pool below the fee owed.
contract SwapFeeHarness {
    PerpStorage internal s;

    function seedTotalMargin(uint128 tm) external {
        s.solvencyState.totalMargin = tm;
    }

    function totalMargin() external view returns (uint128) {
        return s.solvencyState.totalMargin;
    }

    function removeSwapFees(uint256 protocolFeeAmt, uint256 creatorFeeAmt, uint256 insuranceFeeAmt) external {
        SwapResult memory sr;
        sr.delta = toBalanceDelta(0, 0);
        sr.protocolFeeAmt = protocolFeeAmt;
        sr.creatorFeeAmt = creatorFeeAmt;
        sr.insuranceFeeAmt = insuranceFeeAmt;
        PerpLogic.removeSwapFeesFromMargin(s, sr);
    }
}

/// @title Repro_SolvencyWrap
/// @notice Mechanism-C Medium PoCs. Both `rd2-M-05` (Taker Fees Wrap Total Margin) and `rd2-M-06`
///         (Lazy Funding Wraps Total Margin) reach the SAME unchecked `totalMargin -= fees` subtraction
///         in `removeSwapFeesFromMargin`. Their difference is only the trigger that leaves `totalMargin`
///         below the fee owed: for M-05 an outsized taker-fee event; for M-06 accrued funding having
///         already drained the tracked pool. Baseline `unchecked -=` WRAPS the `uint128` to a near-max
///         value (a huge phantom margin pool that then under-haircuts every later socialization). The
///         Mechanism-C fix saturates the subtraction at zero, so the pool settles correctly.
///
/// Written so each test PASSES iff the fix is present (saturation). Against the pre-fix `unchecked -=`
/// each asserts the wrap and fails.
contract Repro_SolvencyWrap is Test {
    SwapFeeHarness internal h;

    function setUp() public {
        h = new SwapFeeHarness();
    }

    /// rd2-M-05: an outsized taker-fee event whose fees exceed the tracked pool must not wrap totalMargin.
    function test_rd2_M_05_taker_fees_do_not_wrap_total_margin() public {
        h.seedTotalMargin(100); // small tracked pool
        // Fees owed exceed the pool. Baseline: unchecked `100 - 150` wraps to ~uint128.max.
        h.removeSwapFees(100, 30, 20); // total 150 > 100

        assertEq(h.totalMargin(), 0, "fix: totalMargin saturates at zero, no wrap");
        // Guard: it must not have wrapped anywhere near the uint128 ceiling.
        assertLt(h.totalMargin(), type(uint128).max / 2, "no underflow wrap to a huge phantom pool");
    }

    /// rd2-M-06: after lazy funding has drained the tracked pool below the swap fee, the same subtraction
    /// must settle to zero rather than wrap. Modelled by a pool already reduced to just under the fee.
    function test_rd2_M_06_lazy_funding_drained_pool_does_not_wrap() public {
        h.seedTotalMargin(1); // funding has all but exhausted the tracked pool
        h.removeSwapFees(1, 1, 0); // fee 2 > 1

        assertEq(h.totalMargin(), 0, "fix: drained pool saturates at zero under the fee subtraction");
        assertLt(h.totalMargin(), type(uint128).max / 2, "no underflow wrap");
    }

    /// Sanity: when the pool covers the fee, the subtraction is exact (fix does not change the happy path).
    function test_swap_fee_exact_when_pool_covers() public {
        h.seedTotalMargin(1_000_000);
        h.removeSwapFees(400, 300, 300); // total 1000
        assertEq(h.totalMargin(), 999_000, "exact subtraction when pool covers the fee");
    }
}
