// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Pricing} from "src/modules/Pricing.sol";

import {WidePriceImpact} from "../../utils/PerpTestModules.sol";
import "src/libraries/Constants.sol";

import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

/// @dev Focused live-market properties for the default Pricing module, including bounded mark behavior during
/// AMM manipulation and divergence between mark valuation and execution.
///
/// The band is opened up here: anchored to the mark, it refuses exactly the amm pushes these cases rely on once the
/// index has moved. Removing that gate keeps each case a statement about the mark alone.
contract BoundedMarkPriceTest is Base {
    using FixedPointMathLib for *;

    /// @dev Beacon levels as a fraction of INITIAL_INDEX. At 19/25 ($38) the long clears its liquidation
    /// threshold on the bounded mark ($41.80) but not on the bare index; at 18/25 ($36) it fails both.
    uint256 internal constant HEALTHY_LONG_NUM = 19;
    uint256 internal constant LIQUIDATABLE_LONG_NUM = 18;

    Pricing internal pricingModule;

    function setUp() public override {
        super.setUp();

        pricingModule = new Pricing(users.owner, MAX_PREMIUM_RATIO);
        Modules memory boundedModules = modules;
        boundedModules.pricing = pricingModule;
        boundedModules.priceImpact = new WidePriceImpact();

        perp = createPerp(boundedModules);

        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    // Happy paths

    /// @dev An adversarial swap right before a liquidation cannot make a healthy position eligible, in either
    /// direction. `PositionPreview.liquidatable` and `backstoppable` mirror the gates inside liquidate* and
    /// backstop*, and the long and maker paths are also exercised against the real calls. The up-push is the case
    /// that matters for the maker: it walks the range, which sells perps for USD, and that inventory swap must not
    /// inflate the maker's value at the frozen mark.
    function test_liquidation_SameBlockAmmMoveDownCannotCreateEligibility() public {
        _settleIndexAt(HEALTHY_LONG_NUM);
        _assertNothingEligible("positions must start healthy");

        _pushAmmDown();

        _assertNothingEligible("amm move down created eligibility");
    }

    function test_liquidation_SameBlockAmmMoveUpCannotCreateEligibility() public {
        _settleIndexAt(HEALTHY_LONG_NUM);
        _assertNothingEligible("positions must start healthy");

        _pushAmmUp();

        _assertNothingEligible("amm move up created eligibility");
    }

    /// @dev With the amm parked at ~$50 and the index at $38, the raw EMA premium is ~$12 and the mark caps out
    /// at index + 10%.
    /// @dev Long, short and maker health all read the same module output.
    /// @dev The amm is not a mark input and same-block EMAs are frozen (dt == 0), so a swap that moves the pool
    /// leaves every open position's mark, value and equity untouched.
    /// @dev The converse: a same-block amm move cannot rescue an already-eligible position.
    function test_liquidation_SameBlockAmmMoveCannotRemoveEligibility() public {
        _settleIndexAt(LIQUIDATABLE_LONG_NUM);
        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "long must start liquidatable");

        _pushAmmUp();

        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "amm move rescued the long");

        uint128 takerAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, takerAmount);

        assertEq(position(perp, posIds.taker1).delta.amount0(), 0, "liquidation must still close the position");
    }

    // Helpers

    /// @dev The amm can still reach the mark, but only once the EMA absorbs the move, and never past the bound.
    /// @dev The stored ratio is read on every call, so tightening it reprices positions that are already open,
    /// with no beacon update and no EMA movement.
    /// @dev Only risk accounting moves to the bounded mark. Closing still settles from the pool's BalanceDelta,
    /// so the holder is paid the amm price (~$50) rather than the mark ($41.80): a mark-settled close would have
    /// returned exactly the previewed equity, and the actual payout exceeds it by the mark-vs-amm gap on this
    /// size, less swap fees and slippage.
    /// @dev Drops the beacon to `num/25` of the opening index and settles the EMAs against it, leaving the amm
    /// parked where the opening trades left it.
    function _settleIndexAt(uint256 num) internal {
        moveIndexAndSettle(perp, INITIAL_INDEX * num / 25, 1 days);
    }

    function _pushAmmDown() internal {
        (,, uint256 before,) = perp.poolState();
        _attackerSwap(-1e6);
        (,, uint256 afterSwap,) = perp.poolState();
        assertLt(afterSwap, before.mulWad(0.98e18), "the swap must actually move the amm down");
    }

    function _pushAmmUp() internal {
        (,, uint256 before,) = perp.poolState();
        _attackerSwap(1e6);
        (,, uint256 afterSwap,) = perp.poolState();
        assertGt(afterSwap, before.mulWad(1.02e18), "the swap must actually move the amm up");
    }

    /// @dev Opens a heavily overmargined taker purely to move the pool price inside the price-impact band.
    function _attackerSwap(int256 perpDelta) internal {
        openTaker(
            OpenTakerParams({
                holder: users.attacker,
                margin: 500e6,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(perpDelta),
                deadline: EXPIRE_AFTER
            })
        );
    }

    /// @dev Every position's preview reports neither eligibility, the maker is sized by its live inventory at the
    /// mark, and the real gates agree: liquidation and backstop revert for the long and the maker. The maker
    /// liquidation is partial so utilization never binds.
    function _assertNothingEligible(string memory reason) internal view {
        uint256[3] memory ids = [posIds.taker1, posIds.taker2, posIds.maker1];
        for (uint256 i; i < ids.length; ++i) {
            PositionPreview memory pv = perp.previewPosition(ids[i]);
            assertFalse(pv.liquidatable, string.concat(reason, ": liquidatable"));
            assertFalse(pv.backstoppable, string.concat(reason, ": backstoppable"));
        }

        PositionPreview memory maker = perp.previewPosition(posIds.maker1);
        assertEq(maker.value, _makerInventoryAtMark(maker.markPrice), string.concat(reason, ": maker value"));
    }

    /// @dev The maker range's live inventory valued at mark, recomputed from pool state. A same-block walk swaps
    /// perps for USD inside the range; the perps it sold must never be added on top of their proceeds.
    function _makerInventoryAtMark(uint256 mark) internal view returns (uint256) {
        Maker memory maker = makerDetails(perp, posIds.maker1);
        (, uint160 sqrtAmmPrice,,) = perp.poolState();
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(
            sqrtAmmPrice,
            TickMath.getSqrtPriceAtTick(maker.tickLower),
            TickMath.getSqrtPriceAtTick(maker.tickUpper),
            maker.liquidity
        );
        return perps.fullMulDiv(mark, Q96) + usd;
    }
}
