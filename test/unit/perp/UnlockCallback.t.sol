// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Errors} from "src/libraries/Errors.sol";
import {POOL_MANAGER} from "src/libraries/Constants.sol";
import {AdjustMakerParams} from "src/libraries/Structs.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

contract UnlockCallbackTest is Base {
    using BalanceDeltaLibrary for BalanceDelta;

    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.expectRevert(Errors.NotPoolManager.selector);
        perp.unlockCallback("");
    }

    function test_unlockCallback_Reverts_InvalidCallbackAction() public {
        // any action other than MODIFY_LIQUIDITY (0) or SWAP (1) must revert.
        vm.prank(address(POOL_MANAGER));
        vm.expectRevert(Errors.InvalidCallbackAction.selector);
        perp.unlockCallback(abi.encode(uint8(2), ""));
    }

    /// @dev Covers Perp's signed claim settlement, using the deltas the action accepted from the pool.
    function test_unlockCallback_SettlesMarketClaimsForLiquidityAndSwaps() public {
        uint256 claims0 = POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId());
        uint256 claims1 = POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
        openMaker1();
        BalanceDelta makerDelta = perp.positions(posIds.maker1).delta;
        _assertClaimDelta(claims0, claims1, makerDelta);

        claims0 = POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId());
        claims1 = POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
        openTaker1();
        _assertClaimDelta(claims0, claims1, perp.positions(posIds.taker1).delta);

        claims0 = POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId());
        claims1 = POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
        AdjustMakerParams memory params = makerMarginParams(posIds.maker1, 0);
        params.liquidityDelta = -int128(MAKER_1_LIQUIDITY / 2);
        vm.prank(users.maker1);
        perp.adjustMaker(params);
        _assertClaimDelta(claims0, claims1, perp.positions(posIds.maker1).delta - makerDelta);

        claims0 = POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId());
        claims1 = POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));
        _assertClaimDelta(claims0, claims1, BalanceDelta.wrap(0));
    }

    function _assertClaimDelta(uint256 before0, uint256 before1, BalanceDelta delta) internal view {
        assertEq(
            int256(POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId())), int256(before0) + delta.amount0()
        );
        assertEq(
            int256(POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId())), int256(before1) + delta.amount1()
        );
    }
}
