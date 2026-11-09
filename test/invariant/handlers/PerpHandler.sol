// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IFees } from "src/interfaces/modules/IFees.sol";
import { MIN_TICK, MAX_TICK, TICK_SPACING, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    AdjustMakerParams,
    MoveMakerParams,
    AdjustTakerParams,
    OpenMakerParams,
    OpenTakerParams
} from "src/libraries/Structs.sol";
import { FlatMarginRatios } from "./../../mocks/MarginRatios.sol";
import { TestnetUSDC } from "./../../utils/TestnetUSDC.sol";
import { PostconditionsPerp } from "./postconditions/PostconditionsPerp.sol";
import { PreconditionsPerp } from "./preconditions/PreconditionsPerp.sol";

abstract contract PerpHandler is PreconditionsPerp, PostconditionsPerp {
    function openMaker(
        uint256 actorSeed,
        uint128 marginRaw,
        uint128 liquidityRaw,
        int24 tickLowerRaw,
        int24 tickUpperRaw,
        uint256 rangeSeed
    )
        public
    {
        OpenMakerParams memory p =
            _openMakerPreconditions(actorSeed, marginRaw, liquidityRaw, tickLowerRaw, tickUpperRaw, rangeSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.openMaker, (p)));
        _openMakerPostconditions(success, rd, p);
    }

    function adjustMaker(uint256 posSeed, int128 marginDeltaRaw, int128 liquidityDeltaRaw) public {
        AdjustMakerParams memory p = _adjustMakerPreconditions(posSeed, marginDeltaRaw, liquidityDeltaRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.adjustMaker, (p)));
        _adjustMakerPostconditions(success, rd, p);
    }

    /// @notice Exercises atomic range changes through the same accounting observers as other maker actions.
    function moveMaker(
        uint256 posSeed,
        int24 lowerRaw,
        int24 upperRaw,
        uint128 liquidityRaw,
        int128 marginRaw,
        uint256 rangeSeed
    )
        public
    {
        MoveMakerParams memory p =
            _moveMakerPreconditions(posSeed, lowerRaw, upperRaw, liquidityRaw, marginRaw, rangeSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.moveMaker, (p)));
        _moveMakerPostconditions(success, rd, p);
    }

    function liquidateMaker(uint256 posSeed, uint256 recipientSeed, uint128 liquidityAmountRaw) public {
        (uint256 posId, address feeRecipient, uint128 amount) =
            _liquidateMakerPreconditions(posSeed, recipientSeed, liquidityAmountRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(IPerp.liquidateMaker, (posId, feeRecipient, amount)));
        _liquidateMakerPostconditions(success, rd, posId);
    }

    function backstopMaker(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) public {
        (uint256 posId, uint128 marginIn, address positionRecipient) =
            _backstopMakerPreconditions(posSeed, recipientSeed, marginRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(
            address(perp), abi.encodeCall(IPerp.backstopMaker, (posId, marginIn, positionRecipient, _deadline()))
        );
        _backstopMakerPostconditions(success, rd, posId, marginIn, positionRecipient);
    }

    function openTaker(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw) public {
        OpenTakerParams memory p = _openTakerPreconditions(actorSeed, marginRaw, perpDeltaRaw);
        if (caller == address(0)) return;
        _armBandCheck();
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.openTaker, (p)));
        _openTakerPostconditions(success, rd, p);
    }

    function adjustTaker(uint256 posSeed, int128 marginDeltaRaw, int256 perpDeltaRaw, bool reduceOnly) public {
        AdjustTakerParams memory p = _adjustTakerPreconditions(posSeed, marginDeltaRaw, perpDeltaRaw, reduceOnly);
        if (caller == address(0)) return;
        int128 oldBase = perp.positions(p.posId).delta.amount0();
        if (p.perpDelta != 0) _armBandCheck();
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.adjustTaker, (p)));
        _adjustTakerPostconditions(success, rd, p, oldBase);
    }

    function liquidateTaker(uint256 posSeed, uint256 recipientSeed, uint128 perpAmountRaw) public {
        (uint256 posId, address feeRecipient, uint128 amount) =
            _liquidateTakerPreconditions(posSeed, recipientSeed, perpAmountRaw);
        if (caller == address(0)) return;
        _armBandCheck();
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(IPerp.liquidateTaker, (posId, feeRecipient, amount)));
        _liquidateTakerPostconditions(success, rd, posId, amount);
    }

    function backstopTaker(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) public {
        (uint256 posId, uint128 marginIn, address positionRecipient) =
            _backstopTakerPreconditions(posSeed, recipientSeed, marginRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(
            address(perp), abi.encodeCall(IPerp.backstopTaker, (posId, marginIn, positionRecipient, _deadline()))
        );
        _backstopTakerPostconditions(success, rd, posId, marginIn, positionRecipient);
    }

    function donate(uint128 amountRaw) public {
        uint128 amount = _donatePreconditions(amountRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.donate, (amount)));
        _donatePostconditions(success, rd, amount);
    }

    /// @notice Attempts a market touch and checks its postconditions.
    /// @return success Whether the market touch succeeded.
    function touch() public returns (bool success) {
        caller = actors.pick(0);
        bytes memory rd;
        (success, rd) = _call(address(perp), abi.encodeCall(IPerp.touch, ()));
        _touchPostconditions(success, rd);
    }

    /// @notice Commits isolated long-only and short-only utilization intervals against unchanged maker geometry.
    function probeUtilizationRouting() public {
        if (!_setProbeFees(longUtilProbeFees)) return;
        hevm.warp(block.timestamp + 1);
        if (!touch()) {
            _setProbeFees(baseFees);
            return;
        }

        if (!_setProbeFees(shortUtilProbeFees)) {
            _setProbeFees(baseFees);
            return;
        }
        hevm.warp(block.timestamp + 1);
        if (!touch()) {
            _setProbeFees(baseFees);
            return;
        }

        _setProbeFees(baseFees);
    }

    function _setProbeFees(IFees fees) private returns (bool success) {
        caller = governor;
        bytes memory rd;
        (success, rd) = _call(address(perp), abi.encodeCall(IPerp.setFeesModule, (fees)));
        _perpWritePostconditions(success, rd);
    }

    function syncProtocolFee() public {
        caller = actors.pick(0);
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.syncProtocolFee, ()));
        _syncProtocolFeePostconditions(success, rd);
    }

    function collectCreatorFees(uint256 recipientSeed) public {
        address recipient = _collectFeesPreconditions(FEE_RECIPIENT, recipientSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.collectCreatorFees, (recipient)));
        _collectFeesPostconditions(success, rd);
    }

    function collectProtocolFees(uint256 recipientSeed) public {
        address recipient = _collectFeesPreconditions(owner, recipientSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.collectProtocolFees, (recipient)));
        _collectFeesPostconditions(success, rd);
    }

    function setPermissionlessDonationsEnabled(bool enabled) public {
        caller = FEE_RECIPIENT;
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(IPerp.setPermissionlessDonationsEnabled, (enabled)));
        _setDonationsPostconditions(success, rd);
    }

    function lowerTvlCap(uint256 capSeed) public {
        uint256 newTvlCap = _lowerTvlCapPreconditions(capSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.lowerTvlCap, (newTvlCap)));
        _tvlCapPostconditions(success, rd);
    }

    function setTvlCap(uint256 capSeed) public {
        uint256 newTvlCap = _setTvlCapPreconditions(capSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(IPerp.setTvlCap, (newTvlCap)));
        _tvlCapPostconditions(success, rd);
    }

    /// @dev Gifts and claims raw USDC outside the accounted-flow handler.
    function claimSurplus(uint256 raw) public {
        uint256 gift = raw % 1_000_000e6;
        address actor = actors.pick(raw);
        if (gift != 0 && actor != address(0)) {
            hevm.prank(owner);
            TestnetUSDC(USDC).mint(actor, gift);
            hevm.prank(actor);
            SafeTransferLib.safeTransfer(USDC, address(perp), gift);
            store.recordUsdcIn(gift);
        }

        uint256 balanceBefore = SafeTransferLib.balanceOf(USDC, address(perp));
        uint256 accounted = perp.accountedTvl();
        uint256 cap = balanceBefore > accounted ? balanceBefore - accounted : 0;
        uint256 recipientBefore = SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT);
        bytes32 booksBefore = keccak256(abi.encode(perp.solvencyState(), perp.feeFund()));
        bytes32 controllerBefore = _surplusControllerState();

        hevm.prank(governor);
        (bool ok, bytes memory rd) = address(perp).call(abi.encodeCall(IPerp.claimSurplus, (FEE_RECIPIENT)));
        if (!ok) {
            if (cap != 0 || keccak256(rd) != keccak256(abi.encodeWithSelector(Errors.NoSurplus.selector))) {
                store.markClaimSurplusMismatch();
            }
            return;
        }

        uint256 amount = abi.decode(rd, (uint256));
        uint256 left = balanceBefore - SafeTransferLib.balanceOf(USDC, address(perp));
        uint256 paid = SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT) - recipientBefore;
        if (
            cap == 0 || amount != cap || left != cap || paid != cap
                || booksBefore != keccak256(abi.encode(perp.solvencyState(), perp.feeFund()))
                || controllerBefore != _surplusControllerState()
        ) store.markClaimSurplusMismatch();
        store.recordUsdcOut(paid);
    }

    function _surplusControllerState() private view returns (bytes32) {
        (uint128 capacity, uint128 available, uint128 refill, uint48 lastUpdated) = controller.rateLimit();
        return keccak256(
            abi.encode(
                capacity,
                available,
                refill,
                lastUpdated,
                controller.totalReserved(),
                controller.nextClaimId(),
                SafeTransferLib.balanceOf(USDC, address(controller))
            )
        );
    }

    /// @dev Two in-band makers + thin long, crash the index, fully liquidate the taker so accountBadDebt runs.
    function createBadDebtScenario(uint256 actorSeed, uint256 recipientSeed) public {
        (
            OpenMakerParams memory maker,
            OpenMakerParams memory maker2,
            OpenTakerParams memory taker,
            address liquidationFeeRecipient
        ) = _createBadDebtScenarioPreconditions(actorSeed, recipientSeed);
        if (maker.holder == address(0)) return;

        (, uint256 takerId, bool bookOk) = _openBadDebtBook(maker, maker2, taker);
        if (!bookOk) return;

        _moveIndexAndAccrue(INITIAL_INDEX / 2, 1 days);

        int256 amt0 = perp.positions(takerId).delta.amount0();
        uint128 amount = uint128(uint256(amt0 < 0 ? -amt0 : amt0));
        caller = taker.holder;
        _snapshotQuote(takerId);
        _armBandCheck();
        _snapshotFunding(takerId);
        (bool liqOk, bytes memory liqRd) =
            _call(address(perp), abi.encodeCall(IPerp.liquidateTaker, (takerId, liquidationFeeRecipient, amount)));
        _liquidateTakerPostconditions(liqOk, liqRd, takerId, amount);
    }

    /// @dev Seeds a two-spacing range around the live tick so later taker actions cross initialized ticks
    /// instead of almost always remaining inside broad ranges.
    function openNarrowMaker(uint256 actorSeed) public {
        OpenMakerParams memory p = _openMakerPreconditions(actorSeed, 1000e6, 1e7, 0, 0, 1);
        if (p.holder == address(0)) return;

        (int24 tick,,,) = perp.poolState();
        int24 aligned = tick - (tick % TICK_SPACING);
        if (aligned <= MIN_TICK || aligned >= MAX_TICK) return;
        p.tickLower = aligned - TICK_SPACING;
        p.tickUpper = aligned + TICK_SPACING;
        _execOpenMaker(p);
    }

    /// @dev Deterministically seeds otherwise rare risk states, then applies one transition. The choices cover
    /// partial/full maker liquidation, taker partial liquidation/backstop, maker backstop, a cash-only maker
    /// close, and conversion after adverse accrual. Existing global properties judge every result.
    // Keep the related settlement cases together in this test helper.
    // solhint-disable-next-line code-complexity
    function exerciseLiquidationPaths(uint256 choice) public {
        choice %= 7;

        uint256 makerId;
        uint256 takerId;
        if (choice == 4) {
            OpenMakerParams memory cashMaker = _openMakerPreconditions(choice, 200e6, 5e8, 0, 0, 2);
            if (cashMaker.holder == address(0)) return;
            (bool openOk, bytes memory openRd) = _execOpenMaker(cashMaker);
            if (!openOk) return;
            makerId = abi.decode(openRd, (uint256));
        } else {
            (OpenMakerParams memory maker, OpenMakerParams memory maker2, OpenTakerParams memory taker,) =
                _createBadDebtScenarioPreconditions(choice, choice + 1);
            if (maker.holder == address(0)) return;
            bool bookOk;
            (makerId, takerId, bookOk) = _openBadDebtBook(maker, maker2, taker);
            if (!bookOk) return;
        }

        if (choice == 6) _moveIndexAndAccrue(INITIAL_INDEX * 3 / 2, 1 days);
        if (!_installRiskRatios()) return;

        address feeRecipient = actors.pick(choice + 1);
        address actor = actors.pick(choice + 2);
        if (feeRecipient == address(0) || actor == address(0)) return;

        if (choice == 0) {
            _scenarioLiquidateMaker(makerId, perp.makerDetails(makerId).liquidity / 10, actor, feeRecipient);
        } else if (choice == 1 || choice == 4 || choice == 6) {
            _scenarioLiquidateMaker(makerId, perp.makerDetails(makerId).liquidity, actor, feeRecipient);
        } else if (choice == 2) {
            _scenarioBackstopTaker(takerId, actor, actors.pick(3));
        } else if (choice == 3) {
            int256 amount0 = perp.positions(takerId).delta.amount0();
            uint128 amount = uint128(uint256(amount0 < 0 ? -amount0 : amount0) / 2);
            _scenarioLiquidateTaker(takerId, amount, actor, feeRecipient);
        } else {
            _scenarioBackstopMaker(makerId, actor, actors.pick(3));
        }
    }

    function _installRiskRatios() private returns (bool ok) {
        FlatMarginRatios riskRatios = new FlatMarginRatios(4e6, 3e6, 2e6, 4e6, 3e6, 2e6);
        caller = governor;
        bytes memory rd;
        (ok, rd) = _call(address(perp), abi.encodeCall(IPerp.setMarginRatiosModule, (riskRatios)));
        _perpWritePostconditions(ok, rd);
    }

    function _scenarioLiquidateMaker(uint256 posId, uint128 amount, address actor, address feeRecipient) private {
        _snapshotQuote(posId);
        _snapshotFunding(posId);
        caller = actor;
        (bool ok, bytes memory rd) =
            _call(address(perp), abi.encodeCall(IPerp.liquidateMaker, (posId, feeRecipient, amount)));
        _liquidateMakerPostconditions(ok, rd, posId);
    }

    function _scenarioLiquidateTaker(uint256 posId, uint128 amount, address actor, address feeRecipient) private {
        _snapshotQuote(posId);
        _snapshotFunding(posId);
        caller = actor;
        _armBandCheck();
        (bool ok, bytes memory rd) =
            _call(address(perp), abi.encodeCall(IPerp.liquidateTaker, (posId, feeRecipient, amount)));
        _liquidateTakerPostconditions(ok, rd, posId, amount);
    }

    function _scenarioBackstopMaker(uint256 posId, address actor, address recipient) private {
        uint128 marginIn = 500e6;
        _snapshotFunding(posId);
        _fundAndApprove(actor, address(perp), marginIn);
        caller = actor;
        (bool ok, bytes memory rd) =
            _call(address(perp), abi.encodeCall(IPerp.backstopMaker, (posId, marginIn, recipient, _deadline())));
        _backstopMakerPostconditions(ok, rd, posId, marginIn, recipient);
    }

    function _scenarioBackstopTaker(uint256 posId, address actor, address recipient) private {
        uint128 marginIn = 500e6;
        _snapshotFunding(posId);
        _fundAndApprove(actor, address(perp), marginIn);
        caller = actor;
        (bool ok, bytes memory rd) =
            _call(address(perp), abi.encodeCall(IPerp.backstopTaker, (posId, marginIn, recipient, _deadline())));
        _backstopTakerPostconditions(ok, rd, posId, marginIn, recipient);
    }

    function _openBadDebtBook(
        OpenMakerParams memory maker,
        OpenMakerParams memory maker2,
        OpenTakerParams memory taker
    )
        private
        returns (uint256 makerId, uint256 takerId, bool ok)
    {
        (bool makerOk, bytes memory makerRd) = _execOpenMaker(maker);
        if (!makerOk) return (0, 0, false);
        (bool maker2Ok,) = _execOpenMaker(maker2);
        if (!maker2Ok) return (0, 0, false);

        caller = taker.holder;
        _fundAndApprove(caller, address(perp), taker.margin);
        _armBandCheck();
        (bool takerOk, bytes memory takerRd) = _call(address(perp), abi.encodeCall(IPerp.openTaker, (taker)));
        _openTakerPostconditions(takerOk, takerRd, taker);
        if (!takerOk) return (0, 0, false);

        makerId = abi.decode(makerRd, (uint256));
        takerId = abi.decode(takerRd, (uint256));
        ok = true;
    }

    function _execOpenMaker(OpenMakerParams memory p) private returns (bool ok, bytes memory rd) {
        caller = p.holder;
        _fundAndApprove(caller, address(perp), p.margin);
        (ok, rd) = _call(address(perp), abi.encodeCall(IPerp.openMaker, (p)));
        _openMakerPostconditions(ok, rd, p);
    }
}
