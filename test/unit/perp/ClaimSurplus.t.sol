// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Events.sol";

abstract contract ClaimSurplusBaseTest is Base {
    using SafeTransferLib for address;

    Perp internal perp;
    uint256 internal makerId;
    uint256 internal takerId;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setTimelock, (1 days)));
        perp.setTimelock(1 days);
        vm.stopPrank();
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerId = perp.openMaker(maker1Params);
        vm.stopPrank();
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function _accounted() internal view returns (uint256) {
        FeeFund memory fees = perp.feeFund();
        return uint256(perp.solvencyState().totalMargin) + uint256(fees.insurance) + uint256(fees.creatorFees)
            + uint256(fees.protocolFees);
    }

    function _books() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                perp.solvencyState(),
                perp.feeFund(),
                perp.positions(makerId),
                perp.positions(takerId),
                perp.makerDetails(makerId),
                perp.takerDetails(takerId),
                perp.cumulatives(),
                perp.rates(),
                perp.openInterest(),
                perp.capacity()
            )
        );
    }

    function _submit(bytes memory data) internal {
        vm.prank(PERP_OWNER);
        perp.submit(data);
    }

    function _gift(uint256 amount) internal {
        deal(USDC, address(perp), USDC.balanceOf(address(perp)) + amount);
    }

    function _assertRecovery(uint256 giftAmount) internal {
        uint256 accounted = _accounted();
        uint256 recipientBefore = USDC.balanceOf(FEE_RECIPIENT);
        bytes32 booksBefore = _books();
        _gift(giftAmount);
        uint256 surplus = USDC.balanceOf(address(perp)) - accounted;
        bytes memory data = abi.encodeCall(Perp.claimSurplus, (FEE_RECIPIENT));
        _submit(data);
        skip(perp.timelock());
        vm.expectEmit(true, false, false, true, address(perp));
        emit SurplusRecovered(FEE_RECIPIENT, surplus);
        assertEq(perp.claimSurplus(FEE_RECIPIENT), surplus);
        assertEq(USDC.balanceOf(FEE_RECIPIENT), recipientBefore + surplus);
        assertEq(USDC.balanceOf(address(perp)), accounted, "recorded collateral and fees stay in the market");
        assertEq(_books(), booksBefore, "recovery leaves all market accounting unchanged");
        assertEq(perp.executableAt(data), 0, "execution consumes the submitted action");
    }
}

contract ClaimSurplusFuzzTest is ClaimSurplusBaseTest {
    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 1024
    function testFuzz_claimSurplus_LeavesAccountedFunds(uint256 amount) public {
        _assertRecovery(bound(amount, 1, 1_000_000e6));
    }
}

contract ClaimSurplusTest is ClaimSurplusBaseTest {
    using SafeTransferLib for address;

    function test_claimSurplus_ProtectsMarginAndEveryFeeBucket() public {
        FeeFund memory fees = perp.feeFund();
        assertGt(perp.solvencyState().totalMargin, 0);
        assertGt(fees.insurance, 0);
        assertGt(fees.creatorFees, 0);
        assertGt(fees.protocolFees, 0);
        assertEq(USDC.balanceOf(address(perp)), _accounted());
        _assertRecovery(1_000e6);
    }

    function test_claimSurplus_OneAtom() public {
        _assertRecovery(1);
    }

    function test_claimSurplus_AboveUint128Max() public {
        _assertRecovery(uint256(type(uint128).max) + 1);
    }

    function test_claimSurplus_Reverts_WithoutSubmission() public {
        _gift(1e6);
        vm.expectRevert(DataNotTimelocked.selector);
        vm.prank(PERP_OWNER);
        perp.claimSurplus(FEE_RECIPIENT);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.submit(abi.encodeCall(Perp.claimSurplus, (FEE_RECIPIENT)));
    }

    function test_claimSurplus_RequiresDelayAndExactRecipient() public {
        _gift(1e6);
        bytes memory data = abi.encodeCall(Perp.claimSurplus, (FEE_RECIPIENT));
        _submit(data);
        vm.expectRevert(TimelockNotExpired.selector);
        perp.claimSurplus(FEE_RECIPIENT);
        skip(perp.timelock());
        vm.expectRevert(DataNotTimelocked.selector);
        perp.claimSurplus(MAKER_1_HOLDER);
        assertEq(perp.claimSurplus(FEE_RECIPIENT), 1e6);
        vm.expectRevert(DataNotTimelocked.selector);
        perp.claimSurplus(FEE_RECIPIENT);
    }

    function test_claimSurplus_Reverts_NoSurplus() public {
        _submit(abi.encodeCall(Perp.claimSurplus, (FEE_RECIPIENT)));
        skip(perp.timelock());
        vm.expectRevert(NoSurplus.selector);
        perp.claimSurplus(FEE_RECIPIENT);
    }

    function test_claimSurplus_Reverts_BalanceBelowAccounted() public {
        deal(USDC, address(perp), _accounted() - 1);
        _submit(abi.encodeCall(Perp.claimSurplus, (FEE_RECIPIENT)));
        skip(perp.timelock());
        vm.expectRevert(NoSurplus.selector);
        perp.claimSurplus(FEE_RECIPIENT);
    }

    function test_claimSurplus_Reverts_ZeroRecipient() public {
        _gift(1e6);
        _submit(abi.encodeCall(Perp.claimSurplus, (address(0))));
        skip(perp.timelock());
        vm.expectRevert(ZeroAddress.selector);
        perp.claimSurplus(address(0));
    }

    function test_claimSurplus_Reverts_Abdicated() public {
        _gift(1e6);
        _submit(abi.encodeCall(Perp.abdicate, (Perp.claimSurplus.selector)));
        skip(perp.timelock());
        perp.abdicate(Perp.claimSurplus.selector);
        _submit(abi.encodeCall(Perp.claimSurplus, (FEE_RECIPIENT)));
        skip(perp.timelock());
        vm.expectRevert(Abdicated.selector);
        perp.claimSurplus(FEE_RECIPIENT);
    }

    function test_claimSurplus_WhileBeaconUnreadable() public {
        vm.mockCallRevert(address(modules.beacon), abi.encodeWithSignature("index()"), abi.encode("unavailable"));
        _assertRecovery(1e6);
    }

    function test_claimSurplus_RevertingTransferPreservesAccountingAndSubmission() public {
        _gift(1e6);
        bytes memory data = abi.encodeCall(Perp.claimSurplus, (FEE_RECIPIENT));
        _submit(data);
        skip(perp.timelock());
        bytes32 booksBefore = _books();
        uint256 balanceBefore = USDC.balanceOf(address(perp));
        uint256 readyAt = perp.executableAt(data);
        vm.mockCall(USDC, abi.encodeWithSignature("transfer(address,uint256)", FEE_RECIPIENT, 1e6), abi.encode(false));
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        perp.claimSurplus(FEE_RECIPIENT);
        assertEq(_books(), booksBefore);
        assertEq(USDC.balanceOf(address(perp)), balanceBefore);
        assertEq(USDC.balanceOf(FEE_RECIPIENT), 0);
        assertEq(perp.executableAt(data), readyAt);
    }

    function test_claimSurplus_DoesNotUseBadDebtToDiscountAccountedFunds() public {
        vm.mockCall(address(FUNDING), abi.encodeWithSelector(IFunding.funding.selector), abi.encode(int88(1000e18)));
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(AdjustMakerParams(makerId, 0, 0, 0, 0));
        skip(1 days);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerId, LIQUIDATION_FEE_RECIPIENT, uint128(uint256(TAKER_1_PERP_DELTA)));
        assertGt(perp.solvencyState().badDebt, 0, "real settlement creates the bad-debt state");
        _assertRecovery(1e6);
    }
}
