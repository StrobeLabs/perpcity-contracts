// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpAccountingLogic} from "../../../src/libraries/PerpAccountingLogic.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import "../../../src/libraries/Events.sol";
import {PerpStorage, SolvencyState, SwapResult, FeeFund} from "../../../src/libraries/Structs.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

contract LedgerHarness {
    PerpStorage internal s;

    function seed(uint128 margin, uint128 debt, uint80 insurance) external {
        s.solvencyState = SolvencyState(debt, margin);
        s.feeFund.insurance = insurance;
    }

    function state() external view returns (uint128 margin, uint128 debt, uint80 insurance) {
        return (s.solvencyState.totalMargin, s.solvencyState.badDebt, s.feeFund.insurance);
    }

    function payout(int128 amount, address recipient) external {
        PerpLogic.transferMargin(s, -amount, recipient);
    }

    function socialize(uint256 amount) external returns (uint256) {
        return PerpAccountingLogic.socializeLoss(s.solvencyState, amount);
    }

    function donate(uint128 amount) external {
        PerpLogic.donate(s, amount);
    }

    function loss(int256 equity) external {
        PerpLogic.accountBadDebt(s, equity);
    }

    function fees(uint256 creator, uint256 protocol, uint256 insurance) external {
        SwapResult memory sr;
        sr.creatorFeeAmt = creator;
        sr.protocolFeeAmt = protocol;
        sr.insuranceFeeAmt = insurance;
        uint256 credited = PerpAccountingLogic.creditSwapFees(s, sr);
        PerpLogic.removeSwapFeesFromMargin(s, credited);
    }

    function feeFund() external view returns (FeeFund memory) {
        return s.feeFund;
    }

    function debitFees(uint256 amount) external {
        PerpLogic.removeSwapFeesFromMargin(s, amount);
    }
}

abstract contract AccountingBase is Test {
    using SafeTransferLib for address;
    LedgerHarness internal h;

    function setUp() public {
        vm.etch(USDC, address(new TestnetUSDC(address(this))).code);
        h = new LedgerHarness();
    }
}

contract AccountingTest is AccountingBase {
    using SafeTransferLib for address;

    function test_haircutUsesCompleteClaimBase() public {
        h.seed(100e6, 20e6, 0);
        assertEq(h.socialize(12e6), 10e6, "12 claim / 120 claim base: 2 haircut, 10 payout");
    }

    function test_retainedHaircutStaysAccounted() public {
        h.seed(100e6, 20e6, 0);
        deal(USDC, address(h), 100e6);
        h.payout(10e6, address(this));
        (uint128 margin,,) = h.state();
        assertEq(margin, USDC.balanceOf(address(h)), "retained cash must remain in totalMargin");
    }

    function test_debtRepayingDonationStaysAccounted() public {
        h.seed(100e6, 20e6, 0);
        deal(USDC, address(h), 100e6);
        deal(USDC, address(this), 20e6);
        USDC.safeApprove(address(h), 20e6);
        h.donate(20e6);
        (uint128 margin, uint128 debt, uint80 insurance) = h.state();
        assertEq(debt, 0);
        assertEq(uint256(margin) + insurance, USDC.balanceOf(address(h)), "donation must credit a cash bucket");
    }

    function test_consumedInsuranceStaysAccounted() public {
        h.seed(100e6, 0, 20e6);
        deal(USDC, address(h), 120e6);
        h.loss(-20e6);
        (uint128 margin, uint128 debt, uint80 insurance) = h.state();
        assertEq(debt, 0);
        assertEq(uint256(margin) + insurance, USDC.balanceOf(address(h)), "insurance moves into active collateral");
    }

    function test_feeDebitCannotWrapTotalMargin() public {
        h.seed(1e6, 0, 0);
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        h.debitFees(2e6);
    }

    function test_zeroCollateralCanRetireFullyImpairedClaim() public {
        h.seed(0, 20e6, 0);
        assertEq(h.socialize(10e6), 0);
        (, uint128 debt,) = h.state();
        assertEq(debt, 10e6);
    }

    function test_insuranceCoverageCasesAndEvents() public {
        for (uint256 i; i < 3; ++i) {
            uint80 insurance = uint80(i * 20e6);
            uint128 covered = insurance < 30e6 ? insurance : 30e6;
            h.seed(100e6, 7e6, insurance);
            vm.expectEmit(false, false, false, true, address(h));
            emit BadDebtAccounted(30e6, insurance - covered, 37e6 - covered);
            h.loss(-30e6);
            (uint128 margin, uint128 debt, uint80 remaining) = h.state();
            assertEq(margin, 100e6 + covered);
            assertEq(debt, 37e6 - covered);
            assertEq(remaining, insurance - covered);
            assertEq(uint256(margin) + remaining, 100e6 + insurance);
        }
    }

    function test_donationPartialAndExcessCases() public {
        for (uint128 amount = 10e6; amount <= 30e6; amount += 10e6) {
            h.seed(100e6, 20e6, 0);
            deal(USDC, address(h), 100e6);
            deal(USDC, address(this), amount);
            USDC.safeApprove(address(h), amount);
            uint128 payment = amount < 20e6 ? amount : 20e6;
            vm.expectEmit(false, false, false, true, address(h));
            emit Donated(address(this), amount, 20e6 - payment, uint80(amount - payment));
            h.donate(amount);
            (uint128 margin, uint128 debt, uint80 insurance) = h.state();
            assertEq(margin, 100e6 + payment);
            assertEq(debt, 20e6 - payment);
            assertEq(insurance, amount - payment);
            assertEq(uint256(margin) + insurance, USDC.balanceOf(address(h)));
            assertEq(USDC.balanceOf(address(this)), 0);
        }
    }

    function test_claimRoundingAndDebtCap() public {
        h.seed(2, 1, 0);
        assertEq(h.socialize(1), 0, "round impaired portion up");
        (, uint128 debt,) = h.state();
        assertEq(debt, 0);
        assertEq(h.socialize(2), 2, "no haircut after debt is retired");
        h.seed(1, 1, 0);
        assertEq(h.socialize(4), 3, "haircut cannot exceed outstanding debt");
    }

    function test_combinedSettlementKeepsAllCashAccounted() public {
        h.seed(100e6, 0, 20e6);
        deal(USDC, address(h), 120e6);
        h.loss(-50e6);
        h.fees(10e6, 5e6, 4e6);
        uint256 recipientBefore = USDC.balanceOf(address(this));
        h.payout(10e6, address(this));
        (uint128 margin, uint128 debt, uint80 insurance) = h.state();
        assertLt(debt, 30e6);
        assertGt(USDC.balanceOf(address(this)), recipientBefore);
        FeeFund memory fund = h.feeFund();
        assertEq(uint256(margin) + insurance + fund.creatorFees + fund.protocolFees, USDC.balanceOf(address(h)));
        deal(USDC, address(this), debt + 3e6);
        USDC.safeApprove(address(h), debt + 3e6);
        h.donate(debt + 3e6);
        (margin, debt, insurance) = h.state();
        assertEq(debt, 0);
        assertEq(insurance, 3e6);
        assertEq(uint256(margin) + insurance + fund.creatorFees + fund.protocolFees, USDC.balanceOf(address(h)));
    }
}

contract AccountingFuzzTest is AccountingBase {
    using SafeTransferLib for address;

    /// forge-config: ci.fuzz.runs = 2048
    function testFuzz_payoutConservesCashAndClaims(uint128 marginRaw, uint128 debtRaw, uint128 claimRaw) public {
        uint128 margin = uint128(bound(marginRaw, 0, 1e12));
        uint128 debt = uint128(bound(debtRaw, 0, 1e12));
        uint256 base = uint256(margin) + debt;
        uint128 claim = uint128(bound(claimRaw, 0, base));
        uint256 haircut = debt == 0 ? 0 : (uint256(claim) * debt + base - 1) / base;
        h.seed(margin, debt, 0);
        deal(USDC, address(h), margin);
        uint256 beforeRecipient = USDC.balanceOf(address(this));
        vm.expectEmit(false, false, false, true, address(h));
        emit MarginTransferred(-int128(claim), uint128(margin - (claim - haircut)));
        h.payout(int128(claim), address(this));
        (uint128 afterMargin, uint128 afterDebt,) = h.state();
        assertEq(afterMargin, margin - (claim - haircut));
        assertEq(afterDebt, debt - haircut);
        assertEq(USDC.balanceOf(address(this)) - beforeRecipient, claim - haircut);
        assertEq(USDC.balanceOf(address(h)), afterMargin);
        assertEq(uint256(afterMargin) + afterDebt, base - claim);
    }

    /// forge-config: ci.fuzz.runs = 2048
    function testFuzz_feeRepaymentConservesCash(uint128 marginRaw, uint128 debtRaw, uint128 feeRaw) public {
        uint128 margin = uint128(bound(marginRaw, 10, 1e12));
        uint128 debt = uint128(bound(debtRaw, 0, 1e12));
        uint128 fee = uint128(bound(feeRaw, 0, margin / 3));
        h.seed(margin, debt, 0);
        deal(USDC, address(h), margin);
        h.fees(fee, fee, fee);
        FeeFund memory fund = h.feeFund();
        (uint128 afterMargin, uint128 afterDebt,) = h.state();
        assertEq(uint256(afterMargin) + fund.insurance + fund.creatorFees + fund.protocolFees, margin);
        uint256 combined = uint256(fee) * 2;
        uint256 base = uint256(margin) + debt;
        uint256 haircut = (combined * debt + base - 1) / base;
        uint256 insurancePayment = fee < debt - haircut ? fee : debt - haircut;
        assertEq(afterDebt, debt - haircut - insurancePayment);
        assertEq(fund.protocolFees, (combined - haircut) / 2);
        assertEq(fund.creatorFees, combined - haircut - fund.protocolFees);
        assertEq(fund.insurance, fee - insurancePayment);
    }
}
