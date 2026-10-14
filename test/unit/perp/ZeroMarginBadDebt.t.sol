// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {FlatFees, FlatMarginRatios} from "../../utils/PerpTestModules.sol";

/// @dev Issue 371: a claim no larger than outstanding bad debt at exactly zero `totalMargin` pays
/// nothing and retires that much debt.
contract ZeroMarginBadDebtTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    uint128 internal constant MIN_KEPT_MARGIN = MIN_OPENING_MARGIN + 1;

    function setUp() public override {
        super.setUp();

        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);

        Modules memory zeroFeeModules = modules;
        zeroFeeModules.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        perp = createPerp(zeroFeeModules);

        openMaker1();
        openTaker1();
    }

    function test_issue371_FullyImpairedWithdrawalPaysZeroAndReducesBadDebt() public {
        _crashUntilLiquidatable();

        FlatMarginRatios looseRatios = new FlatMarginRatios(1, 0, 0, 0.9e6, 0.5e6, 0.1e6);
        vm.prank(address(marketGovernor));
        perp.setMarginRatiosModule(looseRatios);

        uint256 volume = _closingVolume(posIds.taker1);
        uint256 margin = perp.solvencyState().totalMargin;
        uint128 makerMargin = position(perp, posIds.maker1).margin;
        (uint24 creatorFee, uint256 withdrawAmt) = _feeMatchingMargin(volume, margin, makerMargin);

        if (withdrawAmt != 0) {
            vm.prank(users.maker1);
            perp.adjustMaker(makerMarginParams(posIds.maker1, -withdrawAmt.toInt128()));
        }

        FlatFees creatorFees = new FlatFees(creatorFee, 0, 0, 0, 0, 0);
        vm.prank(address(marketGovernor));
        perp.setFeesModule(creatorFees);

        uint256 marginBeforeClose = perp.solvencyState().totalMargin;
        uint256 expectedFee = volume.fullMulDivUp(creatorFee, E6);
        assertEq(expectedFee, marginBeforeClose, "closing creator fee equals total margin");
        assertEq(perp.feeFund().insurance, 0, "insurance must not refill margin during the close");
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0, "reserve realization must not move margin");

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        SolvencyState memory solvency = perp.solvencyState();
        assertEq(solvency.totalMargin, 0, "liquidation left exactly zero total margin");
        assertGt(solvency.badDebt, 0, "liquidation booked uncovered bad debt");

        uint256 holderBalance = USDC.balanceOf(users.maker1);
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, -1));

        SolvencyState memory solvencyAfter = perp.solvencyState();
        assertEq(solvencyAfter.totalMargin, 0, "zero payout leaves total margin at zero");
        assertEq(solvencyAfter.badDebt, solvency.badDebt - 1, "one-unit claim retires one unit of bad debt");
        assertEq(USDC.balanceOf(users.maker1), holderBalance, "fully impaired withdrawal pays nothing");
        assertEq(perp.positionOwner(posIds.maker1), users.maker1, "maker remains open");
    }

    function _crashUntilLiquidatable() internal {
        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();

        for (uint256 i; i < 10; ++i) {
            if (perp.previewPosition(posIds.taker1).liquidatable) return;
            skip(1 days);
            perp.touch();
        }
        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "taker never became liquidatable");
    }

    function _closingVolume(uint256 posId) internal returns (uint256 volume) {
        uint256 snapshot = vm.snapshotState();
        uint128 perpAmount = fullTakerAmount(posId);
        vm.recordLogs();
        vm.prank(users.liquidator);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, perpAmount);
        SwapResult memory sr = swapResultFromTakerClosed(vm.getRecordedLogs());
        volume = sr.delta.amount1().abs();
        vm.revertToState(snapshot);
    }

    function _feeMatchingMargin(uint256 volume, uint256 margin, uint128 makerMargin)
        internal
        pure
        returns (uint24 creatorFee, uint256 withdrawAmt)
    {
        uint256 withdrawable = makerMargin > MIN_KEPT_MARGIN ? makerMargin - MIN_KEPT_MARGIN : 0;
        uint256 floorMargin = withdrawable >= margin ? 0 : margin - withdrawable;
        uint256 lo = 1;
        uint256 hi = E6;
        uint256 best;
        while (lo <= hi) {
            uint256 mid = (lo + hi) / 2;
            if (volume.fullMulDivUp(mid, E6) >= floorMargin) {
                best = mid;
                hi = mid - 1;
            } else {
                lo = mid + 1;
            }
        }
        uint256 fee = best == 0 ? 0 : volume.fullMulDivUp(best, E6);
        require(best != 0 && fee <= margin && fee != 0, "no creator fee lands on reachable total margin");
        return (uint24(best), margin - fee);
    }
}
