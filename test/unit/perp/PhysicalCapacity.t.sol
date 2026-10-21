// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {PerpMock} from "../../mocks/PerpMock.sol";
import {Base} from "../../Base.sol";

import {Perp} from "src/Perp.sol";

import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

/// @dev Entry-point coverage guards; numeric ledger boundaries live in PhysicalCapacityLedger.t.sol.
contract PhysicalCapacityTest is Base {
    using SafeCastLib for *;

    // Above-price replacement (~$52.46 - ~$60.03): short-close depth only.
    int24 internal constant ABOVE_TICK_LOWER = 39600;
    int24 internal constant ABOVE_TICK_UPPER = 40950;
    uint128 internal constant ABOVE_LIQUIDITY = 100000000;

    uint128 internal constant REPLACEMENT_MARGIN = 100e6;

    function setUp() public override {
        super.setUp();
        upgradeToPerpMock(perp);
        openMaker1();
    }

    // Reverts

    function test_adjustMaker_Reverts_WrongDirectionReplacement() public {
        openTaker1();

        // Above-price liquidity cannot replace depth needed by a long-closing sell.
        openMakerAt(users.maker2, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);
        Maker memory maker1 = makerDetails(perp, posIds.maker1);
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertGt(physicalCapacityX64(maker1.tickLower, maker1.tickUpper, maker1.liquidity, sqrtPrice).longCloseX64, 0);

        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        fullyRemoveMaker1();
    }

    function test_openTaker_Reverts_WhenShortConsumesLongCloseDepth() public {
        openTaker1();

        // Leave some executable depth reserved for the outstanding long.
        openMakerAt(users.maker2, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 3 * MAKER_1_LIQUIDITY / 4);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -(9 * MAKER_1_LIQUIDITY / 10).toInt128()));

        (uint128 longClose,) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        uint256 physicalBound = longClose - oi.long;
        uint256 executionBound = longClose;
        assertGt(executionBound, physicalBound);

        // This short would consume depth reserved for the outstanding long's close.
        uint128 shortAmount = (physicalBound + (executionBound - physicalBound) / 2).toUint128();
        OpenTakerParams memory params = OpenTakerParams({
            holder: users.taker2,
            margin: 30e6,
            perpDelta: -shortAmount.toInt256(),
            amt1Limit: 0,
            maxTotalFee: boundUSwapFee(-shortAmount.toInt256()),
            deadline: EXPIRE_AFTER
        });
        vm.prank(users.taker2);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.openTaker(params);
    }

    function test_liquidateMaker_Reverts_WhenStrandingTakerOi() public {
        openTaker1();
        openMakerAt(users.maker2, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        // drain maker1 into liquidation territory via funding after an index jump
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);

        // Above-price liquidity cannot back the outstanding long's close. Backstop remains available.
        uint128 fullLiquidity = makerDetails(perp, posIds.maker1).liquidity;
        vm.prank(users.liquidator);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, fullLiquidity);
    }

    function test_adjustTaker_Reverts_WhenIncreaseConsumesShortCloseDepth() public {
        openShortCloseGap();
        openTaker1();

        (, uint128 shortClose) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        uint256 physicalBound = shortClose - oi.short;
        uint256 executionBound = shortClose;
        assertGt(executionBound, physicalBound);

        int256 increase = (physicalBound + (executionBound - physicalBound) / 4).toInt256();
        vm.prank(users.taker1);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, increase, false, MAX_AMT1_IN));
    }

    /// @dev A converted taker still needs physical depth in its closing direction.
    function test_adjustMaker_Reverts_ConvertToTaker_WhenConvertedSideLacksCloseDepth() public {
        openTaker1();
        uint256 maker2PosId =
            openMakerAt(users.maker2, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 3 * MAKER_1_LIQUIDITY / 4);
        openMakerAt(users.maker2, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);

        // leave only a sliver of maker1's below-price depth in the pool
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -(9 * MAKER_1_LIQUIDITY / 10).toInt128()));

        // the long closes: its sell is absorbed mostly by maker2, which now holds perp it must return as
        // a long taker if it withdraws
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -TAKER_1_PERP_DELTA, false, 0));

        // Removing maker2 would leave its converted long without closing depth.
        Maker memory maker2 = makerDetails(perp, maker2PosId);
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
        openMakerAt(users.maker2, BELOW_TICK_LOWER, BELOW_TICK_UPPER, BELOW_LIQUIDITY);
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
        openMakerAt(users.maker2, ABOVE_TICK_LOWER, ABOVE_TICK_UPPER, ABOVE_LIQUIDITY);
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
        upgradeToPerpMock(emptyPerp);
        OpenMakerParams memory params = maker1Params();
        params.tickLower = BELOW_TICK_LOWER;
        params.tickUpper = BELOW_TICK_UPPER;
        params.liquidity = BELOW_LIQUIDITY;
        uint256 posId = openMaker(emptyPerp, params);
        addPhysicalResidue(emptyPerp, (1 << 64) + 7, (2 << 64) + 9);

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

    function openMakerAt(address holder, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 posId)
    {
        OpenMakerParams memory params = makerParams(holder, REPLACEMENT_MARGIN, tickLower, tickUpper, liquidity);
        posId = openMaker(params);
    }

    function fullyRemoveMaker1() internal {
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -MAKER_1_LIQUIDITY.toInt128()));
    }

    /// @dev Models an accumulated rotation residue on a market upgraded to `PerpMock`. This isolates the final-exit
    /// guard; it does not reproduce the swaps that create the residue.
    function addPhysicalResidue(Perp market, uint256 longX64, uint256 shortX64) internal {
        PhysicalCapacity memory raw = PerpMock(address(market)).rawPhysicalCapacity();
        PerpMock(address(market))
            .setRawPhysicalCapacity(PhysicalCapacity(raw.longCloseX64 + longX64, raw.shortCloseX64 + shortX64));
    }

    /// @dev Leave some executable depth reserved for the outstanding short.
    function openShortCloseGap() internal returns (uint256 physicalBound, uint256 executionBound) {
        openTaker2();

        openMakerAt(users.maker2, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 3 * MAKER_1_LIQUIDITY / 4);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -(9 * MAKER_1_LIQUIDITY / 10).toInt128()));

        (, uint128 shortClose) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        physicalBound = shortClose - oi.short;
        executionBound = shortClose;
        assertGt(executionBound, physicalBound);
    }
}
