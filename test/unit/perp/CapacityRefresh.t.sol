// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {GasOptimizationEquivalenceFixture, FixedTickBand} from "./GasOptimizationEquivalence.t.sol";
import {LegacyUtilizationTraversal} from "../../utils/LegacyUtilizationTraversal.sol";
import {FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @dev The oracle always traverses current pool state, independently of the production poolMutated flag.
contract CapacityRefreshTest is GasOptimizationEquivalenceFixture {
    function _assertFresh() internal view {
        UtilizationBand memory band = perp.utilizationBand();
        (, uint160 price,,) = perp.poolState();
        Capacity memory expected;
        if (price >= band.lower && price <= band.upper) {
            expected.long = uint128(LegacyUtilizationTraversal._capacity(perp.POOL_ID(), band.lower, true) >> 64);
            expected.short = uint128(LegacyUtilizationTraversal._capacity(perp.POOL_ID(), band.upper, false) >> 64);
        }
        assertEq(abi.encode(perp.capacity()), abi.encode(expected), "cached capacity equals a fresh checked walk");
        OpenInterest memory oi = perp.openInterest();
        uint256 longUtil = expected.long == 0 ? E6 : FixedPointMathLib.min(uint256(oi.long) * E6 / expected.long, E6);
        uint256 shortUtil =
            expected.short == 0 ? E6 : FixedPointMathLib.min(uint256(oi.short) * E6 / expected.short, E6);
        (uint64 longRate, uint64 shortRate) = perp.modules().fees.utilFees(longUtil, shortUtil);
        assertEq(perp.rates().longUtilFeePerDay, longRate);
        assertEq(perp.rates().shortUtilFeePerDay, shortRate);
    }

    function _adjustMaker(uint256 id, int128 margin, int128 liquidity) internal {
        perp.adjustMaker(
            AdjustMakerParams(
                id,
                margin,
                liquidity,
                liquidity > 0 ? type(uint256).max : 0,
                liquidity > 0 ? type(uint256).max : 0,
                EXPIRE_AFTER
            )
        );
        _assertFresh();
    }

    function _adjustTaker(uint256 id, int128 margin, int256 size) internal {
        perp.adjustTaker(
            AdjustTakerParams(
                id, margin, size, size > 0 ? type(uint256).max : 0, type(uint256).max, false, EXPIRE_AFTER
            )
        );
        _assertFresh();
    }

    function test_refresh_MakerOpenAddRemoveMarginCloseAndConversion() public {
        _assertFresh();
        uint256 id = _maker(38550, 42450);
        _assertFresh();
        _adjustMaker(id, 10e6, 0);
        _adjustMaker(id, 0, 100000);
        _adjustMaker(id, 0, -100000);
        _taker(0.01e6);
        _assertFresh();
        _adjustMaker(id, 0, -int128(perp.makerDetails(id).liquidity));
        assertEq(perp.makerDetails(id).liquidity, 0);
        assertTrue(perp.positionOwner(id) != address(0), "full remove must exercise conversion");
        id = _maker(36000, 37020);
        _assertFresh();
        _adjustMaker(id, 0, -int128(perp.makerDetails(id).liquidity));
        assertEq(perp.positionOwner(id), address(0), "below-price maker must close");
    }

    function test_refresh_TakerIncreaseReduceFlipCloseAndMarginOnly() public {
        uint256 id = _taker(0.02e6);
        _assertFresh();
        _adjustTaker(id, 10e6, 0);
        _adjustTaker(id, -1e6, 0);
        _adjustTaker(id, 0, 0.01e6);
        _adjustTaker(id, 0, -0.01e6);
        _adjustTaker(id, 0, -2 * int256(perp.positions(id).delta.amount0()));
        assertLt(perp.positions(id).delta.amount0(), 0, "must exercise side flip");
        _adjustTaker(id, 0, -int256(perp.positions(id).delta.amount0()));
        assertEq(perp.positionOwner(id), address(0));
    }

    function test_refresh_ChangedModuleBoundsCannotReuseOldCapacity() public {
        Capacity memory before = perp.capacity();
        FixedTickBand narrow = new FixedTickBand(39000, 39540);
        vm.prank(perp.governor());
        perp.setPriceImpactModule(narrow);
        _assertFresh();
        assertTrue(keccak256(abi.encode(before)) != keccak256(abi.encode(perp.capacity())));
        FixedTickBand above = new FixedTickBand(42000, 45000);
        vm.prank(perp.governor());
        perp.setPriceImpactModule(above);
        _assertFresh();
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
        _adjustMaker(makers[0], 1e6, 0);
    }

    function _liquidationSubjects() internal returns (uint256 maker, uint256 taker) {
        maker = perp.openMaker(
            OpenMakerParams(
                address(this), 100e6, 38700, 39540, 335000000, type(uint256).max, type(uint256).max, EXPIRE_AFTER
            )
        );
        taker = _taker(0.25e6);
        FlatMarginRatios ratios = new FlatMarginRatios(16e6, 15e6, 14e6, 16e6, 15e6, 14e6);
        vm.prank(perp.governor());
        perp.setMarginRatiosModule(ratios);
        _assertFresh();
    }

    function test_refresh_PartialAndFullMakerAndTakerLiquidations() public {
        (uint256 maker, uint256 taker) = _liquidationSubjects();
        perp.liquidateMaker(maker, address(this), perp.makerDetails(maker).liquidity / 4);
        _assertFresh();
        perp.liquidateMaker(maker, address(this), perp.makerDetails(maker).liquidity);
        _assertFresh();
        uint128 amount = uint128(perp.positions(taker).delta.amount0());
        perp.liquidateTaker(taker, address(this), amount / 4);
        _assertFresh();
        perp.liquidateTaker(taker, address(this), uint128(perp.positions(taker).delta.amount0()));
        _assertFresh();
        assertEq(perp.positionOwner(taker), address(0));
    }

    function test_refresh_BackstopsPreserveFreshCapacity() public {
        (uint256 maker, uint256 taker) = _liquidationSubjects();
        perp.backstopMaker(maker, 5000e6, address(this), EXPIRE_AFTER);
        _assertFresh();
        perp.backstopTaker(taker, 5000e6, address(this), EXPIRE_AFTER);
        _assertFresh();
    }
}
