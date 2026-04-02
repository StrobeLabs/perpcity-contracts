// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";

contract DonateTest is Base {
    function test_donate_success_transfers_usdc_and_increments_insurance() public {
        (, Perp perp,) = deployBeaconAndPerp();

        address donor = makeAddr("donor");
        uint128 amount = 25e6;

        deal(USDC, donor, amount);

        vm.startPrank(donor);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        perp.donate(amount);
        vm.stopPrank();

        (uint128 insurance, uint128 uncollectedFees) = perp.feeFund();
        assertEq(insurance, amount);
        assertEq(uncollectedFees, 0);
        assertEq(SafeTransferLib.balanceOf(USDC, donor), 0);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), amount);
    }
}
