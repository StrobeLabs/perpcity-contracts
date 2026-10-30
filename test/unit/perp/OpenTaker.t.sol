// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { MIN_OPENING_MARGIN, Q128, Q96, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    Cumulatives,
    FeeFund,
    FundingState,
    OpenInterest,
    OpenTakerParams,
    PhysicalCapacity,
    Position,
    SolvencyState,
    SwapResult,
    Taker
} from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";
import { TakerActionExpected } from "../../utils/TakerActionExpected.sol";

contract OpenTakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    struct SocializedOpen {
        SwapResult swap;
        uint256 nonInsurance;
        uint256 haircut;
        uint256 insuranceRepay;
        uint256 protocolCredit;
        uint256 creatorCredit;
    }

    struct OpenSnapshot {
        uint256 nextPosId;
        Cumulatives cumulatives;
        FundingState funding;
        SolvencyState solvency;
        FeeFund fund;
        uint256 payerBalance;
        uint256 holderBalance;
        uint256 perpBalance;
        int24 tick;
        uint128 liquidity;
    }

    function setUp() public override {
        super.setUp();
        openMaker1();
    }

    // Reverts

    function test_openTaker_Reverts_DeadlineExpired() public {
        OpenTakerParams memory params = taker1Params();
        params.deadline = 0;
        expectRevert_DeadlineExpired(users.taker1, abi.encodeCall(perp.openTaker, (params)));
    }

    function test_openTaker_Reverts_MarginTooHigh() public {
        OpenTakerParams memory params = taker1Params();
        params.margin = uint128(type(int128).max) + 1;

        expectRevert_MarginTooHigh(users.taker1, abi.encodeCall(perp.openTaker, (params)));
    }

    // Valid deadline and signed margin precede holder and position validation.
    function test_openTaker_Reverts_ZeroAddress() public {
        OpenTakerParams memory params = taker1Params();
        params.holder = address(0);

        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_MarginTooLow() public {
        OpenTakerParams memory params = taker1Params();
        params.margin = MIN_OPENING_MARGIN - 1;

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_MarginTooLow_NetOfFees() public {
        OpenTakerParams memory params = taker1Params();
        params.margin = MIN_OPENING_MARGIN;

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_ZeroDelta() public {
        OpenTakerParams memory params = taker1Params();
        params.perpDelta = 0;

        vm.expectRevert(Errors.ZeroDelta.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_MaxAmtExceeded() public {
        OpenTakerParams memory params = taker1Params();
        params.amt1Limit = 0;

        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_MinAmtUnmet() public {
        OpenTakerParams memory params = taker2Params();
        params.amt1Limit = type(uint256).max;

        vm.expectRevert(Errors.MinAmtUnmet.selector);
        vm.prank(users.taker2);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_MaxTotalFeeExceeded() public {
        OpenTakerParams memory params = taker1Params();
        uint256 fee = _openFee(params);
        assertGt(fee, 0);
        params.maxTotalFee = fee - 1;

        vm.expectRevert(Errors.MaxTotalFeeExceeded.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_MarginRatioTooLow() public {
        // a short executed below a slightly raised mark carries ~2 USDC of adverse basis, which
        // must reduce the opening equity even though margin alone would satisfy the requirement
        updateBeacon(INITIAL_INDEX * 21 / 20);

        OpenTakerParams memory params = takerParams(users.taker2, 6e6, -0.8e6);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.taker2);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_InsufficientLiquidityToFill() public {
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        OpenTakerParams memory params =
            takerParams(users.taker1, 1000e6, int256(uint256(shortClose)) + 1, type(uint256).max);
        vm.expectRevert(Errors.InsufficientLiquidityToFill.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    // Happy paths

    function test_openTaker_NetMarginEqualsMinimum() public {
        OpenTakerParams memory params = taker1Params();
        uint256 fee = _openFee(params);
        params.margin = uint128(MIN_OPENING_MARGIN + fee);

        uint256 posId = openTaker(params);
        assertEq(perp.positions(posId).margin, MIN_OPENING_MARGIN);
    }

    function test_openTaker_MaxSignedMarginAccepted() public {
        OpenTakerParams memory params = taker1Params();
        uint256 fee = _openFee(params);
        params.margin = uint128(type(int128).max);
        deal(USDC, users.taker1, params.margin);

        uint256 posId = openTaker(params);
        assertEq(perp.positions(posId).margin, uint256(params.margin) - fee);
        assertEq(USDC.balanceOf(users.taker1), 0);
    }

    function test_openTaker() public {
        // Existing positions establish historical checkpoints that the new positions must inherit.
        openTaker1();
        openTaker2();
        settleNonzeroAccrualHistory();
        // taker2 pays for a taker1 long, then opens its own short
        _assertOpen(taker1Params(), users.taker2);
        _assertOpen(taker2Params(), users.taker2);
    }

    /// @dev Opening margin is credited before the swap so creator/protocol socialization uses
    /// `totalMargin + openingMargin + badDebt` as the claim base.
    function test_openTaker_WithBadDebt_SocializesAgainstOpeningMargin() public {
        (IPerp highFeePerp,,) = createHighFeePerpWithBadDebt();
        SolvencyState memory before = highFeePerp.solvencyState();
        FeeFund memory fundBefore = highFeePerp.feeFund();
        uint128 margin = 100e6;
        uint256 takerBalance = USDC.balanceOf(users.taker1);
        uint256 perpBalance = USDC.balanceOf(address(highFeePerp));
        SocializedOpen memory e = _socializedOpen(highFeePerp, margin);
        vm.expectEmit(address(highFeePerp));
        emit IPerp.LossSocialized(e.nonInsurance, e.haircut, before.badDebt - uint128(e.haircut));
        vm.expectEmit(address(highFeePerp));
        emit IPerp.TakerOpened(
            highFeePerp.nextPosId(),
            users.taker1,
            margin,
            e.swap,
            highFeePerp.cumulatives().fundingX96
        );
        uint256 id = openTaker(highFeePerp, takerParams(users.taker1, margin, TAKER_1_PERP_DELTA, type(uint256).max));
        assertEq(highFeePerp.positions(id).margin, margin - uint256(e.swap.totalFeeAmt));
        FeeFund memory afterFund = highFeePerp.feeFund();
        FeeFund memory expectedFees = FeeFund({
            insurance: (fundBefore.insurance + e.swap.insuranceFeeAmt - e.insuranceRepay).toUint80(),
            creatorFees: (fundBefore.creatorFees + e.creatorCredit).toUint80(),
            protocolFees: (fundBefore.protocolFees + e.protocolCredit).toUint80()
        });
        assertEq(afterFund, expectedFees);
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: (before.badDebt - e.haircut - e.insuranceRepay).toUint128(),
            totalMargin: (before.totalMargin + margin - e.swap.feeFundFeeAmt).toUint128()
        });
        assertEq(highFeePerp.solvencyState(), expectedSolvency);
        assertEq(USDC.balanceOf(users.taker1), takerBalance - margin);
        assertEq(USDC.balanceOf(address(highFeePerp)), perpBalance + margin);
    }

    // Helpers

    function _assertOpen(OpenTakerParams memory params, address payer) internal {
        SwapResult memory expected =
            TakerActionExpected.swap(perp, params.perpDelta, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE);
        params.amt1Limit = expected.delta.amount1().abs();
        params.maxTotalFee = uint256(expected.totalFeeAmt);
        OpenSnapshot memory before;
        before.nextPosId = perp.nextPosId();
        before.cumulatives = perp.cumulatives();
        before.funding = perp.fundingState();
        int256 inventoryAfter = TakerActionExpected.inventoryAfter(perp, params.perpDelta);
        OpenInterest memory oi = perp.openInterest();
        if (params.perpDelta > 0) oi.long += uint256(params.perpDelta).toUint128();
        else oi.short += uint256(-params.perpDelta).toUint128();
        before.solvency = perp.solvencyState();
        before.fund = perp.feeFund();
        before.payerBalance = USDC.balanceOf(payer);
        before.holderBalance = USDC.balanceOf(params.holder);
        before.perpBalance = USDC.balanceOf(address(perp));

        PhysicalCapacity memory physical = perp.rawPhysicalCapacity();
        {
            uint256 filledX64 = uint256(params.perpDelta > 0 ? params.perpDelta : -params.perpDelta) << 64;
            if (params.perpDelta > 0) {
                physical.longCloseX64 += filledX64;
                physical.shortCloseX64 -= filledX64;
            } else {
                physical.longCloseX64 -= filledX64;
                physical.shortCloseX64 += filledX64;
            }
        }
        (before.tick,,, before.liquidity) = perp.poolState();
        int24 tickAfter = TakerActionExpected.tickAfter(perp, params.perpDelta);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(int128(params.margin), before.solvency.totalMargin + params.margin);
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(physical);
        vm.expectEmit(address(perp));
        emit IPerp.TicksCrossed(before.tick, tickAfter, params.perpDelta < 0);
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(oi);
        vm.expectEmit(address(perp));
        emit IPerp.SwapFeesRemovedFromMargin(
            expected.feeFundFeeAmt,
            before.solvency.totalMargin + params.margin - uint128(expected.feeFundFeeAmt)
        );
        vm.expectEmit(address(perp));
        emit IPerp.TakerOpened(before.nextPosId, params.holder, params.margin, expected, before.cumulatives.fundingX96);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(before.nextPosId, address(0), params.holder);
        vm.prank(payer);
        uint256 posId = perp.openTaker(params);

        assertEq(perp.rawPhysicalCapacity(), physical);
        assertEq(
            perp.cumulatives().lpFeeGrowthGlobalX128,
            before.cumulatives.lpFeeGrowthGlobalX128 + expected.lpFeeAmt.fullMulDiv(Q128, before.liquidity)
        );
        assertEq(posId, before.nextPosId);
        assertEq(perp.nextPosId(), before.nextPosId + 1);
        assertEq(perp.positionOwner(posId), params.holder);
        {
            Position memory actual = perp.positions(posId);
            Position memory expectedPosition = Position({
                delta: expected.delta,
                margin: (params.margin - uint256(expected.totalFeeAmt)).toUint128(),
                lastCumlFundingX96: before.cumulatives.fundingX96
            });
            assertEq(actual, expectedPosition);
        }
        {
            Taker memory taker = perp.takerDetails(posId);
            Taker memory expectedTaker;
            if (params.perpDelta > 0) {
                expectedTaker = Taker({
                    lastUtilPaymentsX96: before.cumulatives.longUtilPaymentsX96,
                    lastReserveUtilPaymentsX96: before.cumulatives.longReserveUtilPaymentsX96
                });
            } else {
                expectedTaker = Taker({
                    lastUtilPaymentsX96: before.cumulatives.shortUtilPaymentsX96,
                    lastReserveUtilPaymentsX96: before.cumulatives.shortReserveUtilPaymentsX96
                });
            }
            assertEq(taker, expectedTaker);
        }
        assertEq(perp.openInterest(), oi);
        {
            FundingState memory expectedFunding = FundingState({
                baseX96: before.funding.baseX96 + params.perpDelta * int256(Q96),
                inventoryX96: inventoryAfter,
                makerLiquidity: before.funding.makerLiquidity
            });
            assertEq(perp.fundingState(), expectedFunding);
        }
        assertEq(USDC.balanceOf(payer), before.payerBalance - params.margin);
        if (payer != params.holder) assertEq(USDC.balanceOf(params.holder), before.holderBalance);
        assertEq(USDC.balanceOf(address(perp)), before.perpBalance + params.margin);
        {
            SolvencyState memory expectedSolvency;
            expectedSolvency.totalMargin =
                (before.solvency.totalMargin + params.margin - expected.feeFundFeeAmt).toUint128();
            assertEq(perp.solvencyState(), expectedSolvency);
        }
        {
            FeeFund memory fundAfter = perp.feeFund();
            FeeFund memory expectedFees = FeeFund({
                insurance: (before.fund.insurance + expected.insuranceFeeAmt).toUint80(),
                creatorFees: (before.fund.creatorFees + expected.creatorFeeAmt).toUint80(),
                protocolFees: (before.fund.protocolFees + expected.protocolFeeAmt).toUint80()
            });
            assertEq(fundAfter, expectedFees);
        }
        (,, uint256 priceAfter,) = perp.poolState();
        assertEq(priceAfter, expected.ammPrice);
    }

    function _socializedOpen(IPerp _perp, uint128 margin) internal view returns (SocializedOpen memory e) {
        SolvencyState memory before = _perp.solvencyState();
        assertGt(before.badDebt, 0);
        e.swap = TakerActionExpected.swap(
            _perp,
            TAKER_1_PERP_DELTA,
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            PROTOCOL_FEE,
            HIGH_CREATOR_FEE,
            INS_FEE,
            LP_FEE
        );
        e.nonInsurance = e.swap.protocolFeeAmt + e.swap.creatorFeeAmt;
        uint256 oldBase = uint256(before.totalMargin) + before.badDebt;
        e.haircut = e.nonInsurance.fullMulDivUp(before.badDebt, oldBase + margin).min(before.badDebt);
        assertNotEq(e.haircut, e.nonInsurance.fullMulDivUp(before.badDebt, oldBase).min(before.badDebt));
        uint256 remaining = e.nonInsurance - e.haircut;
        e.protocolCredit = remaining.fullMulDiv(e.swap.protocolFeeAmt, e.nonInsurance);
        e.creatorCredit = remaining - e.protocolCredit;
        e.insuranceRepay = e.swap.insuranceFeeAmt.min(uint256(before.badDebt) - e.haircut);
        e.swap.feeFundFeeAmt = remaining + e.swap.insuranceFeeAmt - e.insuranceRepay;
    }

    /// @dev The total fee of opening `params`, from the pool's geometry, without executing openTaker as its own
    /// oracle.
    function _openFee(OpenTakerParams memory params) internal view returns (uint256) {
        return uint256(
            TakerActionExpected.swap(perp, params.perpDelta, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE)
            .totalFeeAmt
        );
    }
}
