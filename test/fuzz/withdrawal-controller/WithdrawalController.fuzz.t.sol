// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MockPerp} from "../../mocks/Perp.sol";
import {WithdrawalConfig} from "../../../src/libraries/Structs.sol";
import {WithdrawalController} from "../../../src/WithdrawalController.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";

contract WithdrawalControllerFuzzTest is Test {
    address internal constant GUARDIAN = address(0xA11CE);
    WithdrawalController internal controller;
    address internal perp;

    function setUp() public {
        vm.warp(1_700_000_000);
        deployCodeTo("TestnetUSDC.sol", abi.encode(address(this)), USDC);
    }

    function newController(uint128 capacity, uint128 refill, uint48 window) internal returns (WithdrawalController c) {
        c = new WithdrawalController();
        c.initialize(
            address(new MockPerp(GUARDIAN, GUARDIAN)),
            WithdrawalConfig({capacity: capacity, refillPerSecond: refill, challengeWindow: window})
        );
        perp = c.perp();
    }

    /// @dev available never exceeds capacity, for any consume/idle/consume schedule.
    function testFuzz_refill_SaturatesAtCapacity(
        uint128 capacity,
        uint128 refill,
        uint128 firstPayout,
        uint32 elapsed,
        uint128 secondPayout
    ) public {
        controller = newController(capacity, refill, 1 days);

        vm.startPrank(perp);
        controller.requestPayout(address(0xCAFE), firstPayout);
        skip(uint256(elapsed));
        controller.requestPayout(address(0xCAFE), secondPayout);
        vm.stopPrank();

        (uint128 cap, uint128 available,,) = controller.rateLimit();
        assertLe(available, cap, "available exceeded capacity");
    }

    /// @dev The instant path fires exactly when the full amount fits; otherwise the full amount queues and
    /// no partial capacity is consumed.
    function testFuzz_instantOrQueue_FullAmountSemantics(uint128 capacity, uint128 amount) public {
        controller = newController(capacity, 0, 1 days);

        (, uint128 availableBefore,,) = controller.rateLimit();
        vm.prank(perp);
        bool instant = controller.requestPayout(address(0xCAFE), amount);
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
    function testFuzz_refill_LinearUntilSaturation(uint32 elapsed) public {
        uint128 capacity = 1_000_000e6;
        uint128 refill = 3e6;
        controller = newController(capacity, refill, 1 days);

        vm.startPrank(perp);
        controller.requestPayout(address(0xCAFE), capacity); // drain to zero
        skip(uint256(elapsed));
        controller.requestPayout(address(0xCAFE), 0); // trigger refresh
        vm.stopPrank();

        (, uint128 available,,) = controller.rateLimit();
        uint256 expected = uint256(elapsed) * refill;
        if (expected > capacity) expected = capacity;
        assertEq(available, uint128(expected), "refill deviates from linear accrual");
    }
}
