// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";

import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import { USDC } from "src/libraries/Constants.sol";
import { Maker, PositionPreview, SolvencyState } from "src/libraries/Structs.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";

import { Base } from "../../Base.sol";
import { FlatFees } from "../../mocks/Fees.sol";

/// @dev Maker liquidation quotes a gross reward, then socializes and routes each payout separately.
contract LiquidateMakerPayoutTest is Base {
    using SafeCastLib for *;
    using FixedPointMathLib for *;
    using SafeTransferLib for address;

    struct EscrowedCloseExpected {
        SolvencyState solvency;
        uint128 liquidity;
        uint256 gross;
        uint256 ownerGross;
        uint256 ownerHaircut;
        uint256 ownerNet;
        uint256 debtAfterOwner;
        uint256 rewardHaircut;
        uint256 rewardNet;
        uint256 ownerBefore;
        uint256 recipientBefore;
        uint256 perpBefore;
    }

    /// @dev Preview quotes the gross reward; execution applies debt haircuts before funding escrow.
    function test_liquidateMaker_TrueClose_EmitsPreviewedGrossRewardAndEscrowsNetPayouts() public {
        FlatFees highFees = new FlatFees(C_FEE, INS_FEE, LP_FEE, 0.01e18, 0.01e18, 1e6);
        vm.label(address(highFees), "HighLiquidationFees");
        vm.prank(address(governor));
        perp.setFeesModule(highFees);
        openMaker1();
        openMaker2();
        {
            uint256 thinId = openTaker(perp, taker1Params());
            moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
            uint128 thinAmount = fullTakerAmount(perp, thinId);
            vm.prank(users.liquidator);
            perp.liquidateTaker(thinId, users.liquidationFeeRecipient, thinAmount);
            assertGt(perp.solvencyState().badDebt, 0, "a real close establishes debt");
            updateBeacon(INITIAL_INDEX);
            perp.touch();
        }
        uint256 id = openMaker(perp, flatMakerParams());
        EscrowedCloseExpected memory e;
        {
            PositionPreview memory pv = perp.previewPosition(id);
            Maker memory maker = perp.makerDetails(id);
            (, uint160 sqrtPrice,,) = perp.poolState();
            BalanceDelta closingDelta = perp.positions(id).delta
                + removeLiquidityDelta(maker.tickLower, maker.tickUpper, maker.liquidity, sqrtPrice);
            assertEq(closingDelta.amount0(), 0, "true close has no valuation allowance");
            assertTrue(pv.liquidatable);
            e.liquidity = maker.liquidity;
            e.gross = pv.payableLiqFee;
            e.ownerGross = uint256(pv.equity) - e.gross;
        }
        e.solvency = perp.solvencyState();
        e.ownerHaircut = e.ownerGross
            .fullMulDivUp(e.solvency.badDebt, uint256(e.solvency.totalMargin) + e.solvency.badDebt)
            .min(e.solvency.badDebt);
        e.ownerNet = e.ownerGross - e.ownerHaircut;
        e.debtAfterOwner = e.solvency.badDebt - e.ownerHaircut;
        e.rewardHaircut = e.gross
            .fullMulDivUp(e.debtAfterOwner, uint256(e.solvency.totalMargin) - e.ownerNet + e.debtAfterOwner)
            .min(e.debtAfterOwner);
        e.rewardNet = e.gross - e.rewardHaircut;
        assertGt(e.ownerNet, 0);
        assertGt(e.rewardNet, 0);
        assertGt(e.rewardHaircut, 0, "gross reward and queued amount must differ");
        WithdrawalController escrow = WithdrawalController(perp.withdrawalController());
        vm.prank(users.perpOwner);
        escrow.lowerRateLimit(0, 0);
        e.ownerBefore = USDC.balanceOf(users.maker1);
        e.recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        e.perpBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(e.ownerGross, e.ownerHaircut, uint128(e.debtAfterOwner));
        vm.expectEmit(address(escrow));
        emit IWithdrawalController.ClaimCreated(1, users.maker1, uint128(e.ownerNet));
        vm.expectEmit(address(perp));
        emit IPerp.MakerLiquidated(id, users.liquidationFeeRecipient, e.liquidity, e.gross);
        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(e.gross, e.rewardHaircut, uint128(e.debtAfterOwner - e.rewardHaircut));
        vm.expectEmit(address(escrow));
        emit IWithdrawalController.ClaimCreated(2, users.liquidationFeeRecipient, uint128(e.rewardNet));
        vm.prank(users.liquidator);
        perp.liquidateMaker(id, users.liquidationFeeRecipient, e.liquidity);

        assertPendingClaim(escrow, 1, uint128(e.ownerNet), users.maker1);
        assertPendingClaim(escrow, 2, uint128(e.rewardNet), users.liquidationFeeRecipient);
        assertEq(escrow.totalReserved(), e.ownerNet + e.rewardNet);
        assertEq(USDC.balanceOf(address(escrow)), e.ownerNet + e.rewardNet);
        assertEq(USDC.balanceOf(address(perp)), e.perpBefore - e.ownerNet - e.rewardNet);
        assertEq(USDC.balanceOf(users.maker1), e.ownerBefore);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), e.recipientBefore);
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: (e.debtAfterOwner - e.rewardHaircut).toUint128(),
            totalMargin: (uint256(e.solvency.totalMargin) - e.ownerNet - e.rewardNet).toUint128()
        });
        assertEq(perp.solvencyState(), expectedSolvency);
        assertEq(perp.positionOwner(id), address(0));
    }
}
