// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {BalanceDelta, BalanceDeltaLibrary, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {POOL_MANAGER, Q128, TICK_SPACING, USDC} from "src/libraries/Constants.sol";

import {Base} from "../../Base.sol";

contract UnlockCallbackTest is Base {
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeTransferLib for address;

    // Happy paths

    /// @dev Covers Perp's signed claim settlement, using the deltas the action accepted from the pool.
    function test_unlockCallback_SettlesPerpClaimsForLiquidityAndSwaps() public {
        uint256 id0 = uint160(Currency.unwrap(perp.currency0()));
        uint256 id1 = uint160(Currency.unwrap(perp.currency1()));
        vm.startPrank(address(perp));
        POOL_MANAGER.approve(address(perp), id0, 17);
        POOL_MANAGER.approve(address(perp), id1, 23);
        vm.stopPrank();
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

        makerDelta = perp.positions(posIds.maker1).delta;
        (claims0, claims1) = _claims();
        vm.prank(users.maker1);
        perp.moveMaker(
            moveMakerParams(
                posIds.maker1,
                MAKER_1_TICK_LOWER + TICK_SPACING,
                MAKER_1_TICK_UPPER + TICK_SPACING,
                MAKER_1_LIQUIDITY / 2,
                0
            )
        );
        _assertClaimDelta(claims0, claims1, perp.positions(posIds.maker1).delta - makerDelta);
        assertEq(POOL_MANAGER.allowance(address(perp), address(perp), id0), 17);
        assertEq(POOL_MANAGER.allowance(address(perp), address(perp), id1), 23);
    }

    function test_unlockCallback_NativeFeesSettleAsClaimsButNotMakerPrincipal() public {
        openMaker1();
        // Inject native pool fee growth through V4 donation; ordinary Perp swaps have zero native fees.
        POOL_MANAGER.unlock("");
        (, uint160 sqrtPrice,,) = perp.poolState();
        (uint256 amount0, uint256 amount1) =
            principalAmounts(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY / 2, sqrtPrice, false);
        uint256 fees0 = ((100e6 * Q128) / MAKER_1_LIQUIDITY) * MAKER_1_LIQUIDITY / Q128;
        uint256 fees1 = ((200e6 * Q128) / MAKER_1_LIQUIDITY) * MAKER_1_LIQUIDITY / Q128;
        assertGt(fees0, 0);
        assertGt(fees1, 0);
        BalanceDelta oldPrincipal = perp.positions(posIds.maker1).delta;
        (uint256 claims0, uint256 claims1) = _claims();

        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -int128(MAKER_1_LIQUIDITY / 2)));

        BalanceDelta principal = toBalanceDelta(int128(int256(amount0)), int128(int256(amount1)));
        assertEq(
            BalanceDelta.unwrap(perp.positions(posIds.maker1).delta - oldPrincipal), BalanceDelta.unwrap(principal)
        );
        _assertClaimDelta(claims0, claims1, principal + toBalanceDelta(int128(int256(fees0)), int128(int256(fees1))));
    }

    function test_unlockCallback_FailedClaimBurnRollsBackMarketAndPool() public {
        uint256 id0 = uint160(Currency.unwrap(perp.currency0()));
        uint256 claims0 = POOL_MANAGER.balanceOf(address(perp), id0);
        vm.prank(address(perp));
        POOL_MANAGER.transfer(users.attacker, id0, claims0);
        uint256 payerCash = USDC.balanceOf(users.maker1);
        (uint256 before0, uint256 before1) = _claims();

        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        openMaker1();

        assertEq(perp.nextPosId(), 1);
        assertEq(perp.positionOwner(1), address(0));
        assertEq(perp.accountedTvl(), 0);
        assertEq(USDC.balanceOf(users.maker1), payerCash);
        assertEq(StateLibrary.getLiquidity(POOL_MANAGER, perp.poolId()), 0);
        _assertClaimDelta(before0, before1, BalanceDelta.wrap(0));
    }

    function test_unlockCallback_NestedMarketUnlockRollsBackAdjustment() public {
        openMaker1();
        bytes memory position = abi.encode(perp.positions(posIds.maker1), perp.makerDetails(posIds.maker1));
        (uint256 claims0, uint256 claims1) = _claims();
        vm.expectRevert(IPoolManager.AlreadyUnlocked.selector);
        POOL_MANAGER.unlock(abi.encode(true));
        assertEq(abi.encode(perp.positions(posIds.maker1), perp.makerDetails(posIds.maker1)), position);
        _assertClaimDelta(claims0, claims1, BalanceDelta.wrap(0));
    }

    /// @dev Funds native V4 growth with the market's own claims, without moving nontransferable underlying.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER));
        if (data.length != 0) {
            vm.prank(users.maker1);
            perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, 1));
            return "";
        }
        vm.startPrank(address(perp));
        POOL_MANAGER.donate(perp.poolKey(), 100e6, 200e6, "");
        POOL_MANAGER.burn(address(perp), perp.currency0().toId(), 100e6);
        POOL_MANAGER.burn(address(perp), perp.currency1().toId(), 200e6);
        vm.stopPrank();
        return "";
    }

    // Helpers

    /// @dev The market's V4 claims on currency0 (perps) and currency1 (USD).
    function _claims() internal view returns (uint256 claims0, uint256 claims1) {
        claims0 = POOL_MANAGER.balanceOf(address(perp), uint160(Currency.unwrap(perp.currency0())));
        claims1 = POOL_MANAGER.balanceOf(address(perp), uint160(Currency.unwrap(perp.currency1())));
    }

    function _assertClaimDelta(uint256 before0, uint256 before1, BalanceDelta delta) internal view {
        (uint256 claims0, uint256 claims1) = _claims();
        assertEq(int256(claims0), int256(before0) + delta.amount0());
        assertEq(int256(claims1), int256(before1) + delta.amount1());
        assertEq(TransientStateLibrary.currencyDelta(POOL_MANAGER, address(perp), perp.currency0()), 0);
        assertEq(TransientStateLibrary.currencyDelta(POOL_MANAGER, address(perp), perp.currency1()), 0);
        assertEq(TransientStateLibrary.getNonzeroDeltaCount(POOL_MANAGER), 0);
        assertFalse(TransientStateLibrary.isUnlocked(POOL_MANAGER));
    }
}
