// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {Vm} from "forge-std/Vm.sol";
import {FlatMarginRatios} from "../../utils/PerpTestModules.sol";

/// @dev Regression coverage for moveMaker constraints: owner-only, no mid-move conversion, no checkpoint-jump
/// fee mint, and net physical-capacity checks.
contract MoveMakerTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public makerPosId;

    // One tick-spacing shift of maker1's range — comparable notional, distinct ticks.
    int24 public constant NEW_TICK_LOWER = MAKER_1_TICK_LOWER + TICK_SPACING;
    int24 public constant NEW_TICK_UPPER = MAKER_1_TICK_UPPER + TICK_SPACING;

    function setUp() public override {
        super.setUp();
        Modules memory m = modules;
        // Loose init so a same-liquidity tick shift is not rejected for admission alone.
        m.marginRatios = new FlatMarginRatios(0.1e6, 0.05e6, 0.02e6, 0.1e6, 0.05e6, 0.02e6);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();
    }

    function _moveParams(uint256 posId, uint128 liquidity) internal pure returns (MoveMakerParams memory) {
        return MoveMakerParams({
            posId: posId,
            tickLower: NEW_TICK_LOWER,
            tickUpper: NEW_TICK_UPPER,
            liquidity: liquidity,
            removeAmt0Min: 0,
            removeAmt1Min: 0,
            addAmt0Max: type(uint256).max,
            addAmt1Max: type(uint256).max,
            marginDelta: 0,
            deadline: EXPIRE_AFTER
        });
    }

    function test_moveMaker_RewritesRangeSamePosId() public {
        uint256 nextBefore = perp.nextPosId();
        Maker memory before = makerDetails(perp, makerPosId);
        Position memory posBefore = position(perp, makerPosId);

        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(_moveParams(makerPosId, MAKER_1_LIQUIDITY));

        Maker memory after_ = makerDetails(perp, makerPosId);
        assertEq(perp.nextPosId(), nextBefore, "move must not mint a new posId");
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
        assertEq(after_.tickLower, NEW_TICK_LOWER);
        assertEq(after_.tickUpper, NEW_TICK_UPPER);
        assertEq(after_.liquidity, MAKER_1_LIQUIDITY);
        assertTrue(before.tickLower != after_.tickLower || before.tickUpper != after_.tickUpper);
        // Same-block move with marginDelta=0: no fee/funding mint from the range jump.
        assertEq(position(perp, makerPosId).margin, posBefore.margin, "checkpoint jump must not mint margin");
        assertGt(after_.liquidity, 0, "must remain a maker");
    }

    function test_moveMaker_Reverts_UnauthorizedCaller() public {
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        vm.prank(MAKER_2_HOLDER);
        perp.moveMaker(_moveParams(makerPosId, MAKER_1_LIQUIDITY));
    }

    function test_moveMaker_Reverts_IdenticalTicks() public {
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        p.tickLower = MAKER_1_TICK_LOWER;
        p.tickUpper = MAKER_1_TICK_UPPER;
        vm.expectRevert(Errors.IdenticalTicks.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
    }

    function test_moveMaker_Reverts_ZeroLiquidity() public {
        MoveMakerParams memory p = _moveParams(makerPosId, 0);
        vm.expectRevert(Errors.ZeroLiquidity.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
    }

    function test_moveMaker_Reverts_NonMakerPosition() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 takerId = perp.openTaker(taker1Params);
        vm.stopPrank();

        vm.expectRevert(Errors.NonMakerPosition.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.moveMaker(_moveParams(takerId, MAKER_1_LIQUIDITY));
    }

    function test_moveMaker_NoCheckpointJumpFeeMint_AfterAccrual() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        PositionPreview memory previewBefore = perp.previewPosition(makerPosId);
        uint256 marginBefore = position(perp, makerPosId).margin;

        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(_moveParams(makerPosId, MAKER_1_LIQUIDITY));

        Position memory posAfter = position(perp, makerPosId);
        assertEq(posAfter.margin, uint96(uint256(previewBefore.settledMargin)), "only old-range fees settle");
        assertGe(posAfter.margin, marginBefore);
        assertGt(makerDetails(perp, makerPosId).liquidity, 0);
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
    }

    function test_moveMaker_PhysicalCapacityNet_DoesNotFalseRevert() public {
        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        perp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN * 5);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN * 5);
        OpenTakerParams memory longParams = taker1Params;
        longParams.margin = TAKER_1_MARGIN * 5;
        longParams.perpDelta = TAKER_1_PERP_DELTA;
        longParams.maxTotalFee = type(uint256).max;
        perp.openTaker(longParams);
        vm.stopPrank();

        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(_moveParams(makerPosId, MAKER_1_LIQUIDITY));

        assertEq(makerDetails(perp, makerPosId).tickLower, NEW_TICK_LOWER);
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
        assertGt(makerDetails(perp, makerPosId).liquidity, 0);
    }

    function test_moveMaker_PackedOwnerClearedOnClose() public {
        // Open a second below-price maker so a full remove leaves amount0=0 and closes cleanly.
        OpenMakerParams memory below = maker1Params;
        below.holder = MAKER_2_HOLDER;
        below.tickLower = MAKER_2_TICK_LOWER;
        below.tickUpper = MAKER_1_TICK_LOWER;
        below.liquidity = 100_000_000;
        deal(USDC, MAKER_2_OPENER, below.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), below.margin);
        uint256 belowId = perp.openMaker(below);
        vm.stopPrank();

        Maker memory m = makerDetails(perp, belowId);
        vm.prank(MAKER_2_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: belowId,
                marginDelta: 0,
                liquidityDelta: -int128(m.liquidity),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(perp.positionOwner(belowId), address(0), "closed id must have zero owner");
        Position memory ghost = perp.positions(belowId);
        assertEq(ghost.owner, address(0));
        assertEq(uint256(ghost.margin), 0);

        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        vm.prank(MAKER_2_HOLDER);
        perp.moveMaker(_moveParams(belowId, MAKER_1_LIQUIDITY));
    }

    function test_positionOwner_MatchesPackedField() public view {
        assertEq(perp.positionOwner(makerPosId), position(perp, makerPosId).owner);
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
    }

    function test_moduleReads_BundlesClientViews() public view {
        ModuleReads memory r = perp.moduleReads();
        assertEq(r.beaconIndex, INITIAL_INDEX);
        assertGt(r.markPrice, 0);
        assertEq(r.makerInitMr, 0.1e6);
    }

    function test_touch_SameBlock_SkipsCumulativesAccrued_EmitsRates() public {
        vm.recordLogs();
        perp.touch();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool sawCumulatives;
        bool sawRates;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.CumulativesAccrued.selector) sawCumulatives = true;
            if (logs[i].topics[0] == IPerp.RatesAndEmasRefreshed.selector) sawRates = true;
        }
        assertFalse(sawCumulatives, "dt=0 must skip CumulativesAccrued");
        assertTrue(sawRates, "touch must always emit RatesAndEmasRefreshed");
    }
}
