// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Errors} from "src/libraries/Errors.sol";
import {FundingState, Maker, OpenInterest, OpenTakerParams, PhysicalCapacity} from "src/libraries/Structs.sol";
import {Perp} from "src/Perp.sol";

import {Base} from "../../Base.sol";
import {PerpMock} from "../../mocks/PerpMock.sol";

/// @dev Entry-point coverage guards; numeric ledger boundaries live in PhysicalCapacityLedger.t.sol.
contract PhysicalCapacityTest is Base {
    using SafeCastLib for *;

    // Above-price replacement (~$52.46 - ~$60.03): short-close depth only.
    int24 internal constant ABOVE_TICK_LOWER = 39600;
    int24 internal constant ABOVE_TICK_UPPER = 40950;
    uint128 internal constant ABOVE_LIQUIDITY = 100000000;

    function setUp() public override {
        super.setUp();
        upgradeToPerpMock(perp);
        openMaker1();
    }

    // Reverts

    function test_adjustMaker_Reverts_WrongDirectionReplacement() public {
        openTaker1();

        // Above-price liquidity cannot replace depth needed by a long-closing sell.
        openMaker(makerParams(users.maker2, MAKER_2_MARGIN, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY));
        Maker memory maker1 = perp.makerDetails(posIds.maker1);
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertGt(physicalCapacityX64(maker1.tickLower, maker1.tickUpper, maker1.liquidity, sqrtPrice).longCloseX64, 0);

        vm.prank(users.maker1);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -MAKER_1_LIQUIDITY.toInt128()));
    }

    function test_adjustMaker_LastRemovalRejectsExistingOiBackedOnlyByResidue() public {
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            openTaker(i == 0 ? taker1Params() : taker2Params());
            _addPhysicalResidue(perp, uint256(1e6) << 64, uint256(1e6) << 64);

            vm.expectRevert(
                i == 0 ? Errors.LongCloseCapacityExceeded.selector : Errors.ShortCloseCapacityExceeded.selector
            );
            vm.prank(users.maker1);
            perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -MAKER_1_LIQUIDITY.toInt128()));

            assertEq(perp.fundingState().makerLiquidity, MAKER_1_LIQUIDITY);
            assertTrue(vm.revertToStateAndDelete(state));
        }
    }

    function test_openTaker_Reverts_LongCloseCapacityExceeded() public {
        openTaker1();
        _thinMaker1Depth();
        (uint256 physicalBound, uint256 executionBound) = _closeBounds(true);

        // This short would consume depth reserved for the outstanding long's close.
        uint128 shortAmount = (physicalBound + (executionBound - physicalBound) / 2).toUint128();
        OpenTakerParams memory params = takerParams(users.taker2, 30e6, -shortAmount.toInt256());
        vm.prank(users.taker2);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.openTaker(params);
    }

    function test_liquidateMaker_Reverts_LongCloseCapacityExceeded() public {
        openTaker1();
        openMaker(makerParams(users.maker2, MAKER_2_MARGIN, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY));

        // drain maker1 into liquidation territory via funding after an index jump
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);

        // Above-price liquidity cannot back the outstanding long's close. Backstop remains available.
        uint128 fullLiquidity = perp.makerDetails(posIds.maker1).liquidity;
        vm.prank(users.liquidator);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, fullLiquidity);
    }

    function test_adjustTaker_Reverts_ShortCloseCapacityExceeded() public {
        openTaker2();
        _thinMaker1Depth();
        openTaker1();
        (uint256 physicalBound, uint256 executionBound) = _closeBounds(false);

        // This increase would consume depth reserved for the outstanding short's close.
        int256 increase = (physicalBound + (executionBound - physicalBound) / 4).toInt256();
        vm.prank(users.taker1);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, increase));
    }

    /// @dev A converted taker still needs physical depth in its closing direction.
    function test_adjustMaker_Reverts_ConvertedTakerLacksCloseDepth() public {
        openTaker1();
        uint256 maker2PosId = _thinMaker1Depth();
        openMaker(makerParams(users.maker2, MAKER_2_MARGIN, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY));

        // the long closes: its sell is absorbed mostly by maker2, which now holds perp it must return as
        // a long taker if it withdraws
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -TAKER_1_PERP_DELTA));

        // Removing maker2 would leave its converted long without closing depth.
        Maker memory maker2 = perp.makerDetails(maker2PosId);
        OpenInterest memory oi = perp.openInterest();
        assertEq(oi.long, 0);
        assertEq(oi.short, 0);

        vm.prank(users.maker2);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.adjustMaker(adjustMakerParams(maker2PosId, 0, -maker2.liquidity.toInt128()));
    }

    // Happy paths

    function test_openMaker_RangeBelowAmm_AddsOnlyLongCloseCapacity() public {
        PhysicalCapacity memory beforeCap = PerpMock(address(perp)).rawPhysicalCapacity();
        (, uint160 sqrtPrice,,) = perp.poolState();
        PhysicalCapacity memory contribution =
            physicalCapacityX64(BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY, sqrtPrice);
        assertEq(contribution.shortCloseX64, 0);
        PhysicalCapacity memory expected = PhysicalCapacity(
            beforeCap.longCloseX64 + contribution.longCloseX64, beforeCap.shortCloseX64 + contribution.shortCloseX64
        );
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(expected);
        openMaker(makerParams(users.maker2, MAKER_2_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY));
        assertEq(abi.encode(PerpMock(address(perp)).rawPhysicalCapacity()), abi.encode(expected));
    }

    function test_openMaker_RangeAboveAmm_AddsOnlyShortCloseCapacity() public {
        PhysicalCapacity memory beforeCap = PerpMock(address(perp)).rawPhysicalCapacity();
        (, uint160 sqrtPrice,,) = perp.poolState();
        PhysicalCapacity memory contribution =
            physicalCapacityX64(ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY, sqrtPrice);
        assertEq(contribution.longCloseX64, 0);
        PhysicalCapacity memory expected = PhysicalCapacity(
            beforeCap.longCloseX64 + contribution.longCloseX64, beforeCap.shortCloseX64 + contribution.shortCloseX64
        );
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(expected);
        openMaker(makerParams(users.maker2, MAKER_2_MARGIN, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY));
        assertEq(abi.encode(PerpMock(address(perp)).rawPhysicalCapacity()), abi.encode(expected));
    }

    function test_adjustMaker_RemoveLiquidity_DebitsLiveContribution() public {
        openTaker1();
        PhysicalCapacity memory beforeCap = PerpMock(address(perp)).rawPhysicalCapacity();
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint128 removed = MAKER_1_LIQUIDITY / 2;
        PhysicalCapacity memory contribution =
            physicalCapacityX64(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, removed, sqrtPrice);
        PhysicalCapacity memory expected = PhysicalCapacity(
            beforeCap.longCloseX64 - contribution.longCloseX64, beforeCap.shortCloseX64 - contribution.shortCloseX64
        );
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(expected);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -removed.toInt128()));
        assertEq(abi.encode(PerpMock(address(perp)).rawPhysicalCapacity()), abi.encode(expected));
    }

    function test_adjustMaker_LastFlatRemovalClearsResidueAndAllowsRestart() public {
        Perp emptyPerp = createPerp(modules);
        vm.label(address(emptyPerp), "emptyPerp");
        upgradeToPerpMock(emptyPerp);
        uint256 posId = openMaker(
            emptyPerp, makerParams(users.maker1, MAKER_1_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY)
        );
        _addPhysicalResidue(emptyPerp, (1 << 64) + 7, (2 << 64) + 9);

        vm.expectEmit(address(emptyPerp), 1);
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(0, 0));
        vm.prank(users.maker1);
        emptyPerp.adjustMaker(adjustMakerParams(posId, 0, -BELOW_LIQUIDITY.toInt128()));

        assertEq(abi.encode(PerpMock(address(emptyPerp)).rawPhysicalCapacity()), abi.encode(PhysicalCapacity(0, 0)));

        (uint128 longClose, uint128 shortClose) = emptyPerp.physicalCloseCapacity();
        assertEq(longClose, 0);
        assertEq(shortClose, 0);
        assertEq(emptyPerp.positionOwner(posId), address(0));
        FundingState memory fundingState = emptyPerp.fundingState();
        assertEq(fundingState.makerLiquidity, 0);
        assertEq(fundingState.baseX96 + fundingState.inventoryX96, 0);
        openMaker(emptyPerp, maker1Params());
        assertEq(emptyPerp.fundingState().makerLiquidity, MAKER_1_LIQUIDITY);
    }

    // Helpers

    /// @dev Models an accumulated rotation residue on a market upgraded to `PerpMock`. This isolates the final-exit
    /// guard; it does not reproduce the swaps that create the residue.
    function _addPhysicalResidue(Perp _perp, uint256 longX64, uint256 shortX64) internal {
        PhysicalCapacity memory raw = PerpMock(address(_perp)).rawPhysicalCapacity();
        PerpMock(address(_perp))
            .setRawPhysicalCapacity(PhysicalCapacity(raw.longCloseX64 + longX64, raw.shortCloseX64 + shortX64));
    }

    /// @dev Replaces most of maker 1's depth with a smaller maker 2 position over the same range, so the outstanding
    /// takers' closes leave little spare depth. Returns maker 2's position id.
    function _thinMaker1Depth() internal returns (uint256 maker2PosId) {
        maker2PosId = openMaker(
            makerParams(users.maker2, MAKER_2_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 3 * MAKER_1_LIQUIDITY / 4)
        );
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -(9 * MAKER_1_LIQUIDITY / 10).toInt128()));
    }

    /// @dev The close depth of one side: in total (execution bound) and beyond what its open interest reserves
    /// (physical bound). Asserts the open interest reserves some of it.
    function _closeBounds(bool longClose) internal view returns (uint256 physicalBound, uint256 executionBound) {
        (uint128 longCloseCapacity, uint128 shortCloseCapacity) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        executionBound = longClose ? longCloseCapacity : shortCloseCapacity;
        physicalBound = executionBound - (longClose ? oi.long : oi.short);
        assertGt(executionBound, physicalBound);
    }
}
