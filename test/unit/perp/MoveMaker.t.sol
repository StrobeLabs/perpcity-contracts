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
import {WithdrawalController} from "src/WithdrawalController.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {Vm} from "forge-std/Vm.sol";
import {FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import {WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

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
        OpenMakerParams memory neighbor = maker1Params;
        neighbor.holder = MAKER_2_HOLDER;
        neighbor.tickLower = NEW_TICK_LOWER;
        neighbor.tickUpper = NEW_TICK_UPPER;
        deal(USDC, MAKER_2_OPENER, neighbor.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), neighbor.margin);
        perp.openMaker(neighbor);
        vm.stopPrank();
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 11 / 10);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 hours);

        PositionPreview memory previewBefore = perp.previewPosition(makerPosId);
        assertTrue(previewBefore.pendingFunding != 0, "must exercise funding settlement");
        assertGt(previewBefore.pendingLpFees, 0, "must exercise earned fees");
        uint256 marginBefore = position(perp, makerPosId).margin;

        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(_moveParams(makerPosId, MAKER_1_LIQUIDITY));

        Position memory posAfter = position(perp, makerPosId);
        assertEq(posAfter.margin, uint128(uint256(previewBefore.settledMargin)), "only old-range fees settle");
        assertTrue(posAfter.margin != marginBefore, "must settle accrued economics");
        assertGt(perp.makerDetails(makerPosId).lastLpFeeGrowthInsideX128, 0, "new range has historic growth");
        assertEq(perp.previewPosition(makerPosId).pendingLpFees, 0, "historic new-range growth is not earned");
        assertEq(perp.previewPosition(makerPosId).pendingFunding, 0);
        assertGt(makerDetails(perp, makerPosId).liquidity, 0);
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
    }

    function test_moveMaker_PhysicalCapacityNet_DoesNotFalseRevert() public {
        _openLong();
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(AdjustMakerParams(makerPosId, 0, -int128(MAKER_1_LIQUIDITY), 0, 0, EXPIRE_AFTER));

        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(_moveParams(makerPosId, MAKER_1_LIQUIDITY));
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
        assertEq(makerDetails(perp, makerPosId).tickLower, NEW_TICK_LOWER);
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(longClose, perp.openInterest().long);
        assertGe(shortClose, perp.openInterest().short);
    }

    function test_moveMaker_ClosedPositionCannotMove() public {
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
        assertEq(uint256(ghost.margin), 0);

        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        vm.prank(MAKER_2_HOLDER);
        perp.moveMaker(_moveParams(belowId, MAKER_1_LIQUIDITY));
    }

    function _openLong() internal {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function _economicState() internal view returns (bytes32) {
        WithdrawalController c = WithdrawalController(perp.withdrawalController());
        (int24 tick, uint160 sqrtPrice, uint256 price, uint128 liquidity) = perp.poolState();
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        return keccak256(
            abi.encode(
                perp.positions(makerPosId),
                perp.makerDetails(makerPosId),
                perp.fundingState(),
                perp.capacity(),
                longClose,
                shortClose,
                perp.solvencyState(),
                perp.feeFund(),
                perp.openInterest(),
                perp.cumulatives(),
                perp.rates(),
                tick,
                sqrtPrice,
                price,
                liquidity,
                c.totalReserved(),
                c.nextClaimId(),
                USDC.balanceOf(address(perp)),
                USDC.balanceOf(MAKER_1_HOLDER),
                USDC.balanceOf(address(c))
            )
        );
    }

    function _assertMoveReverts(MoveMakerParams memory p, bytes4 error) internal {
        bytes32 before = _economicState();
        vm.expectRevert(error);
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
        assertEq(_economicState(), before, "failed move must roll back all books and payouts");
    }

    function test_moveMaker_Reverts_NonexistentPosition() public {
        _assertMoveReverts(_moveParams(type(uint256).max, MAKER_1_LIQUIDITY), Errors.PositionDoesNotExist.selector);
    }

    function test_moveMaker_Reverts_ExpiredDeadline() public {
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        p.deadline = uint64(block.timestamp - 1);
        _assertMoveReverts(p, Errors.DeadlineExpired.selector);
    }

    function test_moveMaker_Reverts_TicksOutOfBounds() public {
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        p.tickLower = MIN_TICK - TICK_SPACING;
        _assertMoveReverts(p, Errors.TicksOutOfBounds.selector);
    }

    function test_moveMaker_Reverts_MisorderedAndMisalignedTicks() public {
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        bytes32 before = _economicState();
        p.tickLower = p.tickUpper;
        vm.expectRevert(abi.encodeWithSelector(Pool.TicksMisordered.selector, p.tickLower, p.tickUpper));
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
        assertEq(_economicState(), before);
        p.tickLower = NEW_TICK_LOWER + 1;
        vm.expectRevert(abi.encodeWithSelector(TickBitmap.TickMisaligned.selector, p.tickLower, TICK_SPACING));
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
        assertEq(_economicState(), before);
    }

    function test_moveMaker_LegLimitsRollBackDeposit() public {
        deal(USDC, MAKER_1_HOLDER, 10e6);
        vm.prank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 10e6);
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        p.marginDelta = 10e6;
        p.removeAmt1Min = type(uint256).max;
        _assertMoveReverts(p, Errors.MinAmtUnmet.selector);
        p.removeAmt1Min = 0;
        p.removeAmt0Min = type(uint256).max;
        _assertMoveReverts(p, Errors.MinAmtUnmet.selector);
        p.removeAmt0Min = 0;
        p.addAmt0Max = 0;
        _assertMoveReverts(p, Errors.MaxAmtExceeded.selector);
        p.addAmt0Max = type(uint256).max;
        p.addAmt1Max = 0;
        _assertMoveReverts(p, Errors.MaxAmtExceeded.selector);
    }

    function test_moveMaker_HealthFailureRollsBackQueuedPayout() public {
        WithdrawalController c = WithdrawalController(perp.withdrawalController());
        vm.prank(PERP_OWNER);
        c.lowerRateLimit(0, 0);
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY * 100);
        p.marginDelta = -1e6;
        _assertMoveReverts(p, Errors.MarginRatioTooLow.selector);
    }

    function test_moveMaker_FinalCoverageFailureRollsBack() public {
        _openLong();
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        p.tickLower = 42000;
        p.tickUpper = 45000;
        _assertMoveReverts(p, Errors.LongCloseCapacityExceeded.selector);
    }

    function test_moveMaker_DepositAndSharedTickThenRepeatedMove() public {
        deal(USDC, MAKER_1_HOLDER, 10e6);
        vm.prank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 10e6);
        uint256 nextBefore = perp.nextPosId();
        uint256 totalBefore = perp.solvencyState().totalMargin;
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        p.tickLower = MAKER_1_TICK_LOWER;
        p.marginDelta = 10e6;
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
        assertEq(perp.positions(makerPosId).margin, MAKER_1_MARGIN + 10e6);
        assertEq(perp.solvencyState().totalMargin, totalBefore + 10e6);
        p.tickLower = NEW_TICK_LOWER;
        p.marginDelta = 0;
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
        assertEq(perp.nextPosId(), nextBefore);
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER);
        assertEq(perp.positions(makerPosId).margin, MAKER_1_MARGIN + 10e6);
    }

    function test_moveMaker_WithdrawalInstantAndQueued() public {
        WithdrawalController c = WithdrawalController(perp.withdrawalController());
        uint256 wallet = USDC.balanceOf(MAKER_1_HOLDER);
        uint256 total = perp.solvencyState().totalMargin;
        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        p.marginDelta = -1e6;
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), wallet + 1e6);
        assertEq(perp.solvencyState().totalMargin, total - 1e6);

        vm.prank(PERP_OWNER);
        c.lowerRateLimit(0, 0);
        p.tickLower += TICK_SPACING;
        p.tickUpper += TICK_SPACING;
        uint256 claimId = c.nextClaimId();
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), wallet + 1e6);
        assertEq(perp.solvencyState().totalMargin, total - 2e6);
        assertEq(c.totalReserved(), 1e6);
        assertEq(USDC.balanceOf(address(c)), 1e6);
        (uint128 original, uint128 current, address recipient,, ClaimStatus status,) = c.claims(claimId);
        assertEq(original, 1e6);
        assertEq(current, 1e6);
        assertEq(recipient, MAKER_1_HOLDER);
        assertEq(uint256(status), uint256(ClaimStatus.Pending));
    }

    function test_moveMaker_EventPayloadAndCheckpoints() public {
        Maker memory old = perp.makerDetails(makerPosId);
        PositionPreview memory pv = perp.previewPosition(makerPosId);
        vm.recordLogs();
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(_moveParams(makerPosId, MAKER_1_LIQUIDITY));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawMove;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IPerp.PositionOwnerUpdated.selector, "move cannot change ownership");
            if (logs[i].topics[0] != IPerp.MakerMoved.selector) continue;
            sawMove = true;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), MAKER_1_HOLDER);
            assertEq(
                logs[i].data,
                abi.encode(
                    makerPosId,
                    old.tickLower,
                    old.tickUpper,
                    NEW_TICK_LOWER,
                    NEW_TICK_UPPER,
                    old.liquidity,
                    MAKER_1_LIQUIDITY,
                    int128(0),
                    pv.pendingFunding,
                    pv.pendingLpFees
                )
            );
        }
        assertTrue(sawMove);
        assertEq(perp.previewPosition(makerPosId).pendingLpFees, 0);
        assertEq(perp.previewPosition(makerPosId).pendingFunding, 0);
    }

    /// @dev A sole-maker replacement must not carry old swap-rounding residue into its new capacity.
    function test_moveMaker_Reverts_WhenSoleReplacementCannotBackShortOi() public {
        WidePriceImpact wide = new WidePriceImpact();
        vm.prank(address(marketGovernor));
        perp.setPriceImpactModule(wide);

        OpenMakerParams memory m = maker1Params;
        m.margin = 1000e6;
        m.tickLower = 33000;
        m.tickUpper = 44700;
        deal(USDC, MAKER_2_OPENER, m.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), m.margin);
        uint256 remainingMakerId = perp.openMaker(m);
        vm.stopPrank();

        OpenTakerParams memory t = taker2Params;
        t.margin = 1000e6;
        t.perpDelta = -3e6;
        t.maxTotalFee = type(uint256).max;
        deal(USDC, TAKER_2_OPENER, t.margin);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), t.margin);
        perp.openTaker(t);
        vm.stopPrank();

        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(AdjustMakerParams(makerPosId, 0, -int128(MAKER_1_LIQUIDITY), 0, 0, EXPIRE_AFTER));
        assertEq(perp.fundingState().makerLiquidity, m.liquidity, "one maker range remains");

        (, uint160 sqrtPrice,,) = perp.poolState();
        assertLt(sqrtPrice, TickMath.getSqrtPriceAtTick(MAKER_1_TICK_LOWER), "short crossed the narrow maker boundary");
        MoveMakerParams memory p = _moveParams(remainingMakerId, m.liquidity);
        p.tickLower = m.tickLower + TICK_SPACING;
        p.tickUpper = m.tickUpper + TICK_SPACING;
        uint160 lower = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 upper = TickMath.getSqrtPriceAtTick(p.tickUpper);
        (uint256 fullShortX64,) = PerpLogic.calcCapacityX64(sqrtPrice, lower, upper, p.liquidity);
        uint128 shortOi = perp.openInterest().short;
        p.liquidity = uint128(uint256(p.liquidity) * (uint256(shortOi) << 64) / fullShortX64);

        // Independent V4 principal calculation: the replacement lacks one atom needed by the short.
        uint256 replacementShort = SqrtPriceMath.getAmount0Delta(sqrtPrice, upper, p.liquidity, false);
        assertEq(shortOi, 3_000_000);
        assertEq(replacementShort, 2_999_999);
        assertGe(SqrtPriceMath.getAmount0Delta(lower, sqrtPrice, p.liquidity, false), perp.openInterest().long);

        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);
    }

    function test_moveMaker_PreservesOtherMakerCapacity() public {
        OpenMakerParams memory other = maker1Params;
        other.holder = MAKER_2_HOLDER;
        other.margin = 1000e6;
        other.tickLower = 33000;
        other.tickUpper = 44700;
        deal(USDC, MAKER_2_OPENER, other.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), other.margin);
        perp.openMaker(other);
        vm.stopPrank();

        MoveMakerParams memory p = _moveParams(makerPosId, MAKER_1_LIQUIDITY);
        vm.prank(MAKER_1_HOLDER);
        perp.moveMaker(p);

        (, uint160 sqrtPrice,,) = perp.poolState();
        uint256 expectedLong = SqrtPriceMath.getAmount0Delta(
            TickMath.getSqrtPriceAtTick(p.tickLower), sqrtPrice, p.liquidity, false
        )
        + SqrtPriceMath.getAmount0Delta(TickMath.getSqrtPriceAtTick(other.tickLower), sqrtPrice, other.liquidity, false);
        uint256 expectedShort = SqrtPriceMath.getAmount0Delta(
            sqrtPrice, TickMath.getSqrtPriceAtTick(p.tickUpper), p.liquidity, false
        )
        + SqrtPriceMath.getAmount0Delta(sqrtPrice, TickMath.getSqrtPriceAtTick(other.tickUpper), other.liquidity, false);
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        // The ledger floors the sum; independently floored range amounts differ by at most one atom.
        assertApproxEqAbs(longClose, expectedLong, 1);
        assertApproxEqAbs(shortClose, expectedShort, 1);
    }
}
