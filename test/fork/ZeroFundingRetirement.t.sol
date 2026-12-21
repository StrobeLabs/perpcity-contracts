// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IFunding } from "src/interfaces/modules/IFunding.sol";
import { Rates } from "src/libraries/Structs.sol";
import { ZeroFunding } from "src/modules/ZeroFunding.sol";

import { BaseFork } from "./BaseFork.sol";

/// @notice Retiring a deployed v1 market: its governor swaps in ZeroFunding while positions stay open.
contract ZeroFundingRetirementTest is BaseFork {
    ZeroFunding internal zeroFunding;

    function setUp() public override {
        super.setUp();
        createForkMarket(INITIAL_INDEX);
        zeroFunding = new ZeroFunding();
    }

    function _retire() internal {
        vm.prank(market.governor());
        market.setFundingModule(IFunding(address(zeroFunding)));
    }

    function test_retirement_StopsFundingKeepsBorrowFeesAndLetsHoldersExit() public {
        seedForkLiquidity();
        openForkMaker(centeredMakerParams(users.maker1, 200e6, 100e6, 2100));
        uint256 id = openForkTaker(users.taker1, TAKER_1_MARGIN, TAKER_1_PERP_DELTA / 2);
        // A lower index leaves the long's mark above it: funding is live, and the exit trades toward it.
        moveForkIndex(INITIAL_INDEX * 97 / 100, 10 minutes);
        moveForkIndex(INITIAL_INDEX * 97 / 100, 10 minutes);
        assertTrue(market.rates().fundingPerDay != 0, "funding is live before the retirement");

        _retire();

        assertEq(address(market.modules().funding), address(zeroFunding), "zero module installed");
        Rates memory rates = market.rates();
        assertEq(rates.fundingPerDay, 0, "the swap refreshes the cached rate");
        assertGt(uint256(rates.longUtilFeePerDay) + rates.shortUtilFeePerDay, 0, "borrow fees keep accruing");

        // The index keeps publishing through the exit window; accrual never reverts.
        moveForkIndex(INITIAL_INDEX * 95 / 100, 1 days);
        assertEq(market.rates().fundingPerDay, 0, "funding stays zero as the index moves");

        adjustForkTaker(users.taker1, id, 0, -market.positions(id).delta.amount0(), true);
        assertEq(market.openInterest(), forkOpenInterest(0, true), "the holder exits");
    }

    function test_retirement_OnlyTheGovernorSwaps() public {
        vm.expectRevert();
        vm.prank(users.attacker);
        market.setFundingModule(IFunding(address(zeroFunding)));
    }
}
