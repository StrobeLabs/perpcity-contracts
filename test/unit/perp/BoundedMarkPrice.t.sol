// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { Maker, PositionPreview } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

/// @dev Focused live-market properties for the default Pricing module: the bounded mark under same-block AMM
/// manipulation.
///
/// The band is opened up here: anchored to the mark, it refuses exactly the amm pushes these cases rely on once the
/// index has moved. Removing that gate keeps each case a statement about the mark alone.
contract BoundedMarkPriceTest is Base {
    using FixedPointMathLib for *;

    /// @dev Beacon levels as a fraction of INITIAL_INDEX. At 19/25 ($38) the long clears its liquidation
    /// threshold on the bounded mark ($41.80) but not on the bare index; at 18/25 ($36) it fails both.
    uint256 internal constant HEALTHY_LONG_NUM = 19;
    uint256 internal constant LIQUIDATABLE_LONG_NUM = 18;

    // margin and size of the attacker's amm push; each push must move the amm by more than 2%
    uint128 internal constant ATTACKER_MARGIN = 500e6;
    int256 internal constant PUSH_SIZE = 1e6;

    function setUp() public override {
        super.setUp();
        perp = createWidePerp();

        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    // Happy paths

    /// @dev An adversarial swap right before a liquidation cannot make a healthy position eligible, in either
    /// direction. `PositionPreview.liquidatable` and `backstoppable` mirror the gates inside liquidate* and
    /// backstop*. The up-push is the case that matters for the maker: it walks the range, which sells perps for USD,
    /// and that inventory swap must not inflate the maker's value at the frozen mark.
    function test_previewPosition_SameBlockAmmMoveDownCannotCreateEligibility() public {
        _settleIndexAt(HEALTHY_LONG_NUM);
        _assertNothingEligible("positions must start healthy");

        _pushAmmDown();

        _assertNothingEligible("amm move down created eligibility");
    }

    function test_previewPosition_SameBlockAmmMoveUpCannotCreateEligibility() public {
        _settleIndexAt(HEALTHY_LONG_NUM);
        _assertNothingEligible("positions must start healthy");

        _pushAmmUp();

        _assertNothingEligible("amm move up created eligibility");
    }

    /// @dev The converse: a same-block amm move cannot rescue an already-eligible position.
    function test_liquidateTaker_SameBlockAmmMoveCannotRemoveEligibility() public {
        _settleIndexAt(LIQUIDATABLE_LONG_NUM);
        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "long must start liquidatable");

        _pushAmmUp();

        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "amm move rescued the long");

        uint128 takerAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, takerAmount);

        assertEq(perp.positions(posIds.taker1).delta.amount0(), 0, "liquidation must still close the position");
    }

    // Helpers

    /// @dev Drops the beacon to `num/25` of the opening index and settles the EMAs against it, leaving the amm
    /// parked where the opening trades left it.
    function _settleIndexAt(uint256 num) internal {
        moveIndexAndSettle(perp, INITIAL_INDEX * num / 25, 1 days);
    }

    function _pushAmmDown() internal {
        (,, uint256 before,) = perp.poolState();
        _attackerSwap(-PUSH_SIZE);
        (,, uint256 afterSwap,) = perp.poolState();
        assertLt(afterSwap, before.mulWad(0.98e18), "the swap must actually move the amm down");
    }

    function _pushAmmUp() internal {
        (,, uint256 before,) = perp.poolState();
        _attackerSwap(PUSH_SIZE);
        (,, uint256 afterSwap,) = perp.poolState();
        assertGt(afterSwap, before.mulWad(1.02e18), "the swap must actually move the amm up");
    }

    /// @dev Opens a heavily overmargined taker purely to move the pool price.
    function _attackerSwap(int256 perpDelta) internal {
        openTaker(takerParams(users.attacker, ATTACKER_MARGIN, perpDelta));
    }

    /// @dev Every position's preview reports neither eligibility, and the maker is sized by its live inventory at the
    /// mark.
    function _assertNothingEligible(string memory reason) internal {
        uint256[3] memory ids = [posIds.taker1, posIds.taker2, posIds.maker1];
        for (uint256 i; i < ids.length; ++i) {
            PositionPreview memory pv = perp.previewPosition(ids[i]);
            assertFalse(pv.liquidatable, string.concat(reason, ": liquidatable"));
            assertFalse(pv.backstoppable, string.concat(reason, ": backstoppable"));
        }

        PositionPreview memory maker = perp.previewPosition(posIds.maker1);
        assertEq(maker.value, _makerInventoryAtMark(maker.markPrice), string.concat(reason, ": maker value"));

        uint128 takerAmount = fullTakerAmount(posIds.taker1);
        uint128 makerAmount = perp.makerDetails(posIds.maker1).liquidity / 10;
        vm.startPrank(users.liquidator);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, takerAmount);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, makerAmount);
        vm.stopPrank();

        vm.startPrank(users.backstopper);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        vm.stopPrank();
    }

    /// @dev The maker range's live inventory valued at mark, recomputed from pool state. A same-block walk swaps
    /// perps for USD inside the range; the perps it sold must never be added on top of their proceeds.
    function _makerInventoryAtMark(uint256 mark) internal view returns (uint256) {
        Maker memory maker = perp.makerDetails(posIds.maker1);
        (, uint160 sqrtAmmPrice,,) = perp.poolState();
        (uint256 perps, uint256 usd) =
            principalAmounts(maker.tickLower, maker.tickUpper, maker.liquidity, sqrtAmmPrice, false);
        return perps.fullMulDiv(mark, Q96) + usd;
    }
}
