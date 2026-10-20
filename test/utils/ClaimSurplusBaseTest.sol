// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

abstract contract ClaimSurplusBaseTest is Base {
    using SafeTransferLib for address;

    WithdrawalController internal controller;

    function setUp() public virtual override {
        super.setUp();
        perp = createPerp(
            modules, WithdrawalConfig({capacity: 50e6, refillPerSecond: 0, challengeWindow: CHALLENGE_WINDOW})
        );
        controller = WithdrawalController(perp.withdrawalController());
        openMaker1();
        openTaker1();
    }

    function gift(uint256 amount) internal {
        deal(USDC, address(perp), USDC.balanceOf(address(perp)) + amount);
    }

    function books() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                perp.solvencyState(),
                perp.feeFund(),
                perp.positions(posIds.maker1),
                perp.positions(posIds.taker1),
                perp.cumulatives(),
                perp.rates()
            )
        );
    }

    function controllerState() internal view returns (bytes32) {
        (uint128 capacity, uint128 available, uint128 refill, uint48 updated) = controller.rateLimit();
        return keccak256(
            abi.encode(
                capacity,
                available,
                refill,
                updated,
                controller.totalReserved(),
                controller.nextClaimId(),
                USDC.balanceOf(address(controller))
            )
        );
    }

    function assertClaim(uint256 amount) internal {
        uint256 accountedBefore = perp.accountedTvl();
        uint256 recipientBefore = USDC.balanceOf(users.feeRecipient);
        bytes32 booksBefore = books();
        bytes32 controllerBefore = controllerState();
        gift(amount);
        vm.expectEmit(true, false, false, true, address(perp));
        emit IPerp.SurplusRecovered(users.feeRecipient, amount);
        vm.prank(address(marketGovernor));
        assertEq(perp.claimSurplus(users.feeRecipient), amount);
        assertEq(USDC.balanceOf(users.feeRecipient), recipientBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), accountedBefore);
        assertEq(perp.accountedTvl(), accountedBefore);
        assertEq(books(), booksBefore);
        assertEq(controllerState(), controllerBefore);
    }
}
