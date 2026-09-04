// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./preconditions/PreconditionsPerp.sol";
import {PostconditionsPerp} from "./postconditions/PostconditionsPerp.sol";
import {Perp} from "../../../src/Perp.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    OpenMakerParams,
    OpenTakerParams
} from "../../../src/libraries/Structs.sol";

abstract contract PerpHandler is PreconditionsPerp, PostconditionsPerp {
    function openMaker(
        uint256 actorSeed,
        uint128 marginRaw,
        uint128 liquidityRaw,
        int24 tickLowerRaw,
        int24 tickUpperRaw
    ) public {
        OpenMakerParams memory p =
            _openMakerPreconditions(actorSeed, marginRaw, liquidityRaw, tickLowerRaw, tickUpperRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.openMaker, (p)));
        _openMakerPostconditions(success, rd, p);
    }

    function adjustMaker(uint256 posSeed, int128 marginDeltaRaw, int128 liquidityDeltaRaw) public {
        AdjustMakerParams memory p = _adjustMakerPreconditions(posSeed, marginDeltaRaw, liquidityDeltaRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.adjustMaker, (p)));
        _adjustMakerPostconditions(success, rd, p);
    }

    function liquidateMaker(uint256 posSeed, uint256 recipientSeed, uint128 liquidityAmountRaw) public {
        (uint256 posId, address feeRecipient, uint128 amount) =
            _liquidateMakerPreconditions(posSeed, recipientSeed, liquidityAmountRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(Perp.liquidateMaker, (posId, feeRecipient, amount)));
        _liquidateMakerPostconditions(success, rd, posId);
    }

    function backstopMaker(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) public {
        (uint256 posId, uint128 marginIn, address positionRecipient) =
            _backstopMakerPreconditions(posSeed, recipientSeed, marginRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(Perp.backstopMaker, (posId, marginIn, positionRecipient, _deadline())));
        _backstopMakerPostconditions(success, rd, posId, marginIn, positionRecipient);
    }

    function openTaker(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw) public {
        OpenTakerParams memory p = _openTakerPreconditions(actorSeed, marginRaw, perpDeltaRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.openTaker, (p)));
        _openTakerPostconditions(success, rd, p);
    }

    function adjustTaker(uint256 posSeed, int128 marginDeltaRaw, int256 perpDeltaRaw, bool reduceOnly) public {
        AdjustTakerParams memory p = _adjustTakerPreconditions(posSeed, marginDeltaRaw, perpDeltaRaw, reduceOnly);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.adjustTaker, (p)));
        _adjustTakerPostconditions(success, rd, p);
    }

    function liquidateTaker(uint256 posSeed, uint256 recipientSeed, uint128 perpAmountRaw) public {
        (uint256 posId, address feeRecipient, uint128 amount) =
            _liquidateTakerPreconditions(posSeed, recipientSeed, perpAmountRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(Perp.liquidateTaker, (posId, feeRecipient, amount)));
        _liquidateTakerPostconditions(success, rd, posId);
    }

    function backstopTaker(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) public {
        (uint256 posId, uint128 marginIn, address positionRecipient) =
            _backstopTakerPreconditions(posSeed, recipientSeed, marginRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(Perp.backstopTaker, (posId, marginIn, positionRecipient, _deadline())));
        _backstopTakerPostconditions(success, rd, posId, marginIn, positionRecipient);
    }

    function donate(uint128 amountRaw) public {
        uint128 amount = _donatePreconditions(amountRaw);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.donate, (amount)));
        _donatePostconditions(success, rd, amount);
    }

    function touch() public {
        caller = actors.pick(0);
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.touch, ()));
        _touchPostconditions(success, rd);
    }

    function syncProtocolFee() public {
        caller = actors.pick(0);
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.syncProtocolFee, ()));
        _syncProtocolFeePostconditions(success, rd);
    }

    function collectCreatorFees(uint256 recipientSeed) public {
        address recipient = _collectFeesPreconditions(FEE_RECIPIENT, recipientSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.collectCreatorFees, (recipient)));
        _collectFeesPostconditions(success, rd);
    }

    function collectProtocolFees(uint256 recipientSeed) public {
        address recipient = _collectFeesPreconditions(owner, recipientSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.collectProtocolFees, (recipient)));
        _collectFeesPostconditions(success, rd);
    }

    function setPermissionlessDonationsEnabled(bool enabled) public {
        caller = FEE_RECIPIENT;
        (bool success, bytes memory rd) =
            _call(address(perp), abi.encodeCall(Perp.setPermissionlessDonationsEnabled, (enabled)));
        _setDonationsPostconditions(success, rd);
    }

    function lowerTvlCap(uint256 capSeed) public {
        uint256 newTvlCap = _lowerTvlCapPreconditions(capSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.lowerTvlCap, (newTvlCap)));
        _tvlCapPostconditions(success, rd);
    }

    function setTvlCap(uint256 capSeed) public {
        uint256 newTvlCap = _setTvlCapPreconditions(capSeed);
        if (caller == address(0)) return;
        (bool success, bytes memory rd) = _call(address(perp), abi.encodeCall(Perp.setTvlCap, (newTvlCap)));
        _tvlCapPostconditions(success, rd);
    }

    /// @dev Open two in-band makers and a long taker, move the index against the maker, then fully liquidate one.
    function createBadDebtScenario(uint256 actorSeed, uint256 recipientSeed) public {
        (
            OpenMakerParams memory maker,
            OpenMakerParams memory maker2,
            OpenTakerParams memory taker,
            address liquidationFeeRecipient
        ) = _createBadDebtScenarioPreconditions(actorSeed, recipientSeed);
        if (maker.holder == address(0)) return;

        (uint256 posId,, bool bookOk) = _openBadDebtBook(maker, maker2, taker);
        if (!bookOk) return;

        _moveIndexAndAccrue(INITIAL_INDEX * 3 / 2, 7 days);

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        caller = taker.holder;
        (bool liqOk, bytes memory liqRd) =
            _call(address(perp), abi.encodeCall(Perp.liquidateMaker, (posId, liquidationFeeRecipient, liquidity)));
        _liquidateMakerPostconditions(liqOk, liqRd, posId);
    }

    /// @dev Open two makers for capacity and a long taker, crash the index, then backstop with sized margin.
    function createBadDebtViaBackstop(uint256 actorSeed, uint256 backstopperSeed, uint256 recipientSeed) public {
        (
            OpenMakerParams memory maker,
            OpenMakerParams memory maker2,
            OpenTakerParams memory taker,
            address backstopper,
            address positionRecipient,
            uint128 marginIn
        ) = _createBadDebtViaBackstopPreconditions(actorSeed, backstopperSeed, recipientSeed);
        if (maker.holder == address(0)) return;

        (, uint256 posId, bool bookOk) = _openBadDebtBook(maker, maker2, taker);
        if (!bookOk) return;
        _moveIndexAndAccrue(INITIAL_INDEX / 2, 1 days);

        caller = backstopper;
        _fundAndApprove(caller, address(perp), marginIn);
        (bool backstopOk, bytes memory backstopRd) =
            _call(address(perp), abi.encodeCall(Perp.backstopTaker, (posId, marginIn, positionRecipient, _deadline())));
        _backstopTakerPostconditions(backstopOk, backstopRd, posId, marginIn, positionRecipient);
    }

    function _openBadDebtBook(OpenMakerParams memory maker, OpenMakerParams memory maker2, OpenTakerParams memory taker)
        private
        returns (uint256 makerId, uint256 takerId, bool ok)
    {
        caller = maker.holder;
        _fundAndApprove(caller, address(perp), maker.margin);
        (bool makerOk, bytes memory makerRd) = _call(address(perp), abi.encodeCall(Perp.openMaker, (maker)));
        _openMakerPostconditions(makerOk, makerRd, maker);
        if (!makerOk) return (0, 0, false);

        caller = maker2.holder;
        _fundAndApprove(caller, address(perp), maker2.margin);
        (bool maker2Ok, bytes memory maker2Rd) = _call(address(perp), abi.encodeCall(Perp.openMaker, (maker2)));
        _openMakerPostconditions(maker2Ok, maker2Rd, maker2);
        if (!maker2Ok) return (0, 0, false);

        caller = taker.holder;
        _fundAndApprove(caller, address(perp), taker.margin);
        (bool takerOk, bytes memory takerRd) = _call(address(perp), abi.encodeCall(Perp.openTaker, (taker)));
        _openTakerPostconditions(takerOk, takerRd, taker);
        if (!takerOk) return (0, 0, false);

        makerId = abi.decode(makerRd, (uint256));
        takerId = abi.decode(takerRd, (uint256));
        ok = true;
    }
}
