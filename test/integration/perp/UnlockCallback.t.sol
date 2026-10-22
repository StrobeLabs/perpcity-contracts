// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {POOL_MANAGER} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";

import {Base} from "../../Base.sol";

contract UnlockCallbackTest is Base {
    using BalanceDeltaLibrary for BalanceDelta;

    // Reverts

    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.prank(users.attacker);
        vm.expectRevert(Errors.NotPoolManager.selector);
        perp.unlockCallback("");
    }

    function test_unlockCallback_Reverts_InvalidCallbackAction() public {
        // any action other than MODIFY_LIQUIDITY (0) or SWAP (1) must revert.
        vm.prank(address(POOL_MANAGER));
        vm.expectRevert(Errors.InvalidCallbackAction.selector);
        perp.unlockCallback(abi.encode(uint8(2), ""));
    }

    // Happy paths

    /// @dev Covers Perp's signed claim settlement, using the deltas the action accepted from the pool.
    function test_unlockCallback_SettlesPerpClaimsForLiquidityAndSwaps() public {
        (uint256 claims0, uint256 claims1) = _claims();
        openMaker1();
        BalanceDelta makerDelta = perp.positions(posIds.maker1).delta;
        _assertClaimDelta(claims0, claims1, makerDelta);

        (claims0, claims1) = _claims();
        openTaker1();
        _assertClaimDelta(claims0, claims1, perp.positions(posIds.taker1).delta);

        (claims0, claims1) = _claims();
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -int128(MAKER_1_LIQUIDITY / 2)));
        _assertClaimDelta(claims0, claims1, perp.positions(posIds.maker1).delta - makerDelta);

        (claims0, claims1) = _claims();
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));
        _assertClaimDelta(claims0, claims1, BalanceDelta.wrap(0));
    }

    // Helpers

    /// @dev The market's V4 claims on currency0 (perps) and currency1 (USD).
    function _claims() internal view returns (uint256 claims0, uint256 claims1) {
        claims0 = POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId());
        claims1 = POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
    }

    function _assertClaimDelta(uint256 before0, uint256 before1, BalanceDelta delta) internal view {
        (uint256 claims0, uint256 claims1) = _claims();
        assertEq(int256(claims0), int256(before0) + delta.amount0());
        assertEq(int256(claims1), int256(before1) + delta.amount1());
    }
}
