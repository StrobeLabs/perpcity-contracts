// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees, FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Issue 371: a claim no larger than outstanding bad debt at exactly zero `totalMargin` pays
/// nothing and retires that much debt.
contract ZeroMarginBadDebtTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    uint128 internal constant MIN_KEPT_MARGIN = MIN_OPENING_MARGIN + 1;

    Perp internal perp;
    uint256 internal makerPosId;
    uint256 internal takerPosId;

    function setUp() public override {
        super.setUp();

        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);

        Modules memory zeroFeeModules = modules;
        zeroFeeModules.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                zeroFeeModules,
                EMA_WINDOW,
                LATENCY,
                bytes32("issue-371"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function test_issue371_FullyImpairedWithdrawalPaysZeroAndReducesBadDebt() public {
        _crashUntilLiquidatable();

        FlatMarginRatios looseRatios = new FlatMarginRatios(1, 0, 0, 0.9e6, 0.5e6, 0.1e6);
        vm.prank(address(marketGovernor));
        perp.setMarginRatiosModule(looseRatios);

        uint256 volume = _closingVolume(takerPosId);
        uint256 margin = perp.solvencyState().totalMargin;
        uint128 makerMargin = position(perp, makerPosId).margin;
        (uint24 creatorFee, uint256 withdrawAmt) = _feeMatchingMargin(volume, margin, makerMargin);

        if (withdrawAmt != 0) {
            vm.prank(MAKER_1_HOLDER);
            perp.adjustMaker(
                AdjustMakerParams({
                    posId: makerPosId,
                    marginDelta: -withdrawAmt.toInt128(),
                    liquidityDelta: 0,
                    amt0Limit: 0,
                    amt1Limit: 0,
                    deadline: EXPIRE_AFTER
                })
            );
        }

        FlatFees creatorFees = new FlatFees(creatorFee, 0, 0, 0, 0, 0);
        vm.prank(address(marketGovernor));
        perp.setFeesModule(creatorFees);

        uint256 marginBeforeClose = perp.solvencyState().totalMargin;
        uint256 expectedFee = volume.fullMulDivUp(creatorFee, E6);
        assertEq(expectedFee, marginBeforeClose, "closing creator fee equals total margin");
        assertEq(perp.feeFund().insurance, 0, "insurance must not refill margin during the close");
        assertEq(perp.previewPosition(takerPosId).pendingReserveUtil, 0, "reserve realization must not move margin");

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, _fullTakerAmount(takerPosId));

        SolvencyState memory solvency = perp.solvencyState();
        assertEq(solvency.totalMargin, 0, "liquidation left exactly zero total margin");
        assertGt(solvency.badDebt, 0, "liquidation booked uncovered bad debt");

        uint256 holderBalance = USDC.balanceOf(MAKER_1_HOLDER);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPosId,
                marginDelta: -1,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        SolvencyState memory solvencyAfter = perp.solvencyState();
        assertEq(solvencyAfter.totalMargin, 0, "zero payout leaves total margin at zero");
        assertEq(solvencyAfter.badDebt, solvency.badDebt - 1, "one-unit claim retires one unit of bad debt");
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), holderBalance, "fully impaired withdrawal pays nothing");
        assertEq(perp.positionOwner(makerPosId), MAKER_1_HOLDER, "maker remains open");
    }

    function _crashUntilLiquidatable() internal {
        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();

        for (uint256 i; i < 10; ++i) {
            if (perp.previewPosition(takerPosId).liquidatable) return;
            skip(1 days);
            perp.touch();
        }
        assertTrue(perp.previewPosition(takerPosId).liquidatable, "taker never became liquidatable");
    }

    function _closingVolume(uint256 posId) internal returns (uint256 volume) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, _fullTakerAmount(posId));
        SwapResult memory sr = _swapResultFromTakerClosed(vm.getRecordedLogs());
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

    function _fullTakerAmount(uint256 posId) internal view returns (uint128) {
        return int256(position(perp, posId).delta.amount0()).abs().toUint128();
    }

    function _swapResultFromTakerClosed(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (, sr,,,,) = abi.decode(logs[i].data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
                return sr;
            }
        }
        revert("TakerClosed not found");
    }
}
