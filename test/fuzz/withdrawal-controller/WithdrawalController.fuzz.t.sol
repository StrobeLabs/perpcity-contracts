// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Base } from "../../Base.sol";

/// @dev Drives the default market's controller, pranked as the market, after the governor sets the rate limit.
contract WithdrawalControllerFuzzTest is Base {
    function setUp() public override {
        vm.warp(START_TIMESTAMP);
        super.setUp();
    }

    // Happy paths

    /// @dev available never exceeds capacity, for any consume/idle/consume schedule.
    function testFuzz_requestPayout_RefillSaturatesAtCapacity(
        uint128 capacity,
        uint128 refill,
        uint128 firstPayout,
        uint32 elapsed,
        uint128 secondPayout
    )
        public
    {
        _setRateLimit(capacity, refill);

        vm.startPrank(address(perp));
        controller.requestPayout(users.taker1, firstPayout);
        skip(uint256(elapsed));
        controller.requestPayout(users.taker1, secondPayout);
        vm.stopPrank();

        (uint128 cap, uint128 available,,) = controller.rateLimit();
        assertLe(available, cap, "available exceeded capacity");
    }

    /// @dev The instant path fires exactly when the full amount fits; otherwise the full amount queues and
    /// no partial capacity is consumed.
    function testFuzz_requestPayout_InstantOrQueueFullAmount(uint128 capacity, uint128 amount) public {
        _setRateLimit(capacity, 0);

        (, uint128 availableBefore,,) = controller.rateLimit();
        vm.prank(address(perp));
        bool instant = controller.requestPayout(users.taker1, amount);
        (, uint128 availableAfter,,) = controller.rateLimit();

        if (amount <= availableBefore) {
            assertTrue(instant, "payout fitting available capacity must be instant");
            assertEq(availableAfter, availableBefore - amount, "instant payout consumes exactly its amount");
        } else {
            assertFalse(instant, "payout exceeding available capacity must queue");
            assertEq(availableAfter, availableBefore, "queued payout consumes no partial capacity");
            (, uint128 currentAmount,,,,) = controller.claims(1);
            assertEq(currentAmount, amount, "claim escrows the full amount");
        }
    }

    /// @dev Refill accrues linearly under the configured rate until saturation.
    function testFuzz_requestPayout_RefillLinearUntilSaturation(uint32 elapsed) public {
        uint128 capacity = 1_000_000e6;
        uint128 refill = 3e6;
        _setRateLimit(capacity, refill);

        vm.startPrank(address(perp));
        controller.requestPayout(users.taker1, capacity); // drain to zero
        skip(uint256(elapsed));
        controller.requestPayout(users.taker1, 0); // trigger refresh
        vm.stopPrank();

        (, uint128 available,,) = controller.rateLimit();
        uint256 expected = uint256(elapsed) * refill;
        if (expected > capacity) expected = capacity;
        assertEq(available, uint128(expected), "refill deviates from linear accrual");
    }

    // Helpers

    /// @dev Setting the limit refills the bucket first and then clamps it, so it starts full at `capacity`.
    function _setRateLimit(uint128 capacity, uint128 refill) internal {
        vm.prank(address(governor));
        controller.setRateLimit(capacity, refill);
    }
}
