// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./preconditions/PreconditionsPerp.sol";
import {PostconditionsPerp} from "./postconditions/PostconditionsPerp.sol";
import {Perp} from "../../../src/Perp.sol";

abstract contract PerpHandler is PreconditionsPerp, PostconditionsPerp {
    function openMaker(
        uint256 actorSeed,
        uint128 marginRaw,
        uint128 liquidityRaw,
        int24 tickLowerRaw,
        int24 tickUpperRaw
    ) external {
        OpenMakerHandlerParams memory p =
            _openMakerPreconditions(actorSeed, marginRaw, liquidityRaw, tickLowerRaw, tickUpperRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(p.caller, address(perp), abi.encodeCall(Perp.openMaker, (p.params)));
        _openMakerPostconditions(success, rd, p);
    }

    function adjustMaker(uint256 posSeed, int128 marginDeltaRaw, int128 liquidityDeltaRaw) external {
        AdjustMakerHandlerParams memory p = _adjustMakerPreconditions(posSeed, marginDeltaRaw, liquidityDeltaRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(p.caller, address(perp), abi.encodeCall(Perp.adjustMaker, (p.params)));
        _adjustMakerPostconditions(success, rd, p);
    }

    function liquidateMaker(uint256 posSeed, uint256 recipientSeed, uint128 liquidityAmountRaw) external {
        LiquidateMakerHandlerParams memory p = _liquidateMakerPreconditions(posSeed, recipientSeed, liquidityAmountRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(
            p.caller,
            address(perp),
            abi.encodeCall(Perp.liquidateMaker, (p.posId, p.liquidationFeeRecipient, p.liquidityAmount))
        );
        _liquidateMakerPostconditions(success, rd, p);
    }

    function backstopMaker(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) external {
        BackstopMakerHandlerParams memory p = _backstopMakerPreconditions(posSeed, recipientSeed, marginRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(
            p.caller,
            address(perp),
            abi.encodeCall(Perp.backstopMaker, (p.posId, p.marginIn, p.positionRecipient, _deadline()))
        );
        _backstopMakerPostconditions(success, rd, p);
    }

    function openTaker(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw) external {
        OpenTakerHandlerParams memory p = _openTakerPreconditions(actorSeed, marginRaw, perpDeltaRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(p.caller, address(perp), abi.encodeCall(Perp.openTaker, (p.params)));
        _openTakerPostconditions(success, rd, p);
    }

    function adjustTaker(uint256 posSeed, int128 marginDeltaRaw, int256 perpDeltaRaw, bool reduceOnly) external {
        AdjustTakerHandlerParams memory p = _adjustTakerPreconditions(posSeed, marginDeltaRaw, perpDeltaRaw, reduceOnly);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(p.caller, address(perp), abi.encodeCall(Perp.adjustTaker, (p.params)));
        _adjustTakerPostconditions(success, rd, p);
    }

    function liquidateTaker(uint256 posSeed, uint256 recipientSeed, uint128 perpAmountRaw) external {
        LiquidateTakerHandlerParams memory p = _liquidateTakerPreconditions(posSeed, recipientSeed, perpAmountRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(
            p.caller,
            address(perp),
            abi.encodeCall(Perp.liquidateTaker, (p.posId, p.liquidationFeeRecipient, p.perpAmount))
        );
        _liquidateTakerPostconditions(success, rd, p);
    }

    function backstopTaker(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw) external {
        BackstopTakerHandlerParams memory p = _backstopTakerPreconditions(posSeed, recipientSeed, marginRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(
            p.caller,
            address(perp),
            abi.encodeCall(Perp.backstopTaker, (p.posId, p.marginIn, p.positionRecipient, _deadline()))
        );
        _backstopTakerPostconditions(success, rd, p);
    }

    function donate(uint128 amountRaw) external {
        DonateHandlerParams memory p = _donatePreconditions(amountRaw);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(p.caller, address(perp), abi.encodeCall(Perp.donate, (p.amount)));
        _donatePostconditions(success, rd, p);
    }

    function touch() external {
        (bool success, bytes memory rd) = _call(actors.pick(0), address(perp), abi.encodeCall(Perp.touch, ()));
        _touchPostconditions(success, rd);
    }

    function syncProtocolFee() external {
        (bool success, bytes memory rd) = _call(actors.pick(0), address(perp), abi.encodeCall(Perp.syncProtocolFee, ()));
        _syncProtocolFeePostconditions(success, rd);
    }

    function collectCreatorFees(uint256 recipientSeed) external {
        CollectFeesHandlerParams memory p = _collectFeesPreconditions(FEE_RECIPIENT, recipientSeed);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(p.caller, address(perp), abi.encodeCall(Perp.collectCreatorFees, (p.recipient)));
        _collectFeesPostconditions(success, rd);
    }

    function collectProtocolFees(uint256 recipientSeed) external {
        CollectFeesHandlerParams memory p = _collectFeesPreconditions(owner, recipientSeed);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(p.caller, address(perp), abi.encodeCall(Perp.collectProtocolFees, (p.recipient)));
        _collectFeesPostconditions(success, rd);
    }

    function setPermissionlessDonationsEnabled(bool enabled) external {
        (bool success, bytes memory rd) =
            _call(FEE_RECIPIENT, address(perp), abi.encodeCall(Perp.setPermissionlessDonationsEnabled, (enabled)));
        _setDonationsPostconditions(success, rd);
    }

    function lowerTvlCap(uint256 capSeed) external {
        TvlCapHandlerParams memory p = _lowerTvlCapPreconditions(capSeed);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) =
            _call(p.caller, address(perp), abi.encodeCall(Perp.lowerTvlCap, (p.newTvlCap)));
        _tvlCapPostconditions(success, rd);
    }

    function setTvlCap(uint256 capSeed) external {
        TvlCapHandlerParams memory p = _setTvlCapPreconditions(capSeed);
        if (p.caller == address(0)) return;
        (bool success, bytes memory rd) = _call(p.caller, address(perp), abi.encodeCall(Perp.setTvlCap, (p.newTvlCap)));
        _tvlCapPostconditions(success, rd);
    }

    /// @dev Open two in-band makers and a long taker, move the index against the maker, then fully liquidate one.
    function createBadDebtScenario(uint256 actorSeed, uint256 recipientSeed) external {
        BadDebtScenarioHandlerParams memory p = _createBadDebtScenarioPreconditions(actorSeed, recipientSeed);
        if (p.maker.caller == address(0)) return;

        (uint256 posId,, bool bookOk) = _openBadDebtBook(p.maker, p.maker2, p.taker);
        if (!bookOk) return;

        _moveIndexAndAccrue(INITIAL_INDEX * 3 / 2, 7 days);

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        (bool liqOk, bytes memory liqRd) = _call(
            p.taker.caller,
            address(perp),
            abi.encodeCall(Perp.liquidateMaker, (posId, p.liquidationFeeRecipient, liquidity))
        );
        _liquidateMakerPostconditions(
            liqOk,
            liqRd,
            LiquidateMakerHandlerParams({
                caller: p.taker.caller,
                posId: posId,
                liquidationFeeRecipient: p.liquidationFeeRecipient,
                liquidityAmount: liquidity
            })
        );
    }

    /// @dev Open two makers for capacity and a long taker, crash the index, then backstop with sized margin.
    function createBadDebtViaBackstop(uint256 actorSeed, uint256 backstopperSeed, uint256 recipientSeed) external {
        BadDebtViaBackstopHandlerParams memory p =
            _createBadDebtViaBackstopPreconditions(actorSeed, backstopperSeed, recipientSeed);
        if (p.maker.caller == address(0)) return;

        (, uint256 posId, bool bookOk) = _openBadDebtBook(p.maker, p.maker2, p.taker);
        if (!bookOk) return;
        _moveIndexAndAccrue(INITIAL_INDEX / 2, 1 days);

        _fundAndApprove(p.backstopper, address(perp), p.marginIn);
        (bool backstopOk, bytes memory backstopRd) = _call(
            p.backstopper,
            address(perp),
            abi.encodeCall(Perp.backstopTaker, (posId, p.marginIn, p.positionRecipient, _deadline()))
        );
        _backstopTakerPostconditions(
            backstopOk,
            backstopRd,
            BackstopTakerHandlerParams({
                caller: p.backstopper, posId: posId, marginIn: p.marginIn, positionRecipient: p.positionRecipient
            })
        );
    }

    function _openBadDebtBook(
        OpenMakerHandlerParams memory maker,
        OpenMakerHandlerParams memory maker2,
        OpenTakerHandlerParams memory taker
    ) private returns (uint256 makerId, uint256 takerId, bool ok) {
        _fundAndApprove(maker.caller, address(perp), maker.params.margin);
        (bool makerOk, bytes memory makerRd) =
            _call(maker.caller, address(perp), abi.encodeCall(Perp.openMaker, (maker.params)));
        _openMakerPostconditions(makerOk, makerRd, maker);
        if (!makerOk) return (0, 0, false);

        _fundAndApprove(maker2.caller, address(perp), maker2.params.margin);
        (bool maker2Ok, bytes memory maker2Rd) =
            _call(maker2.caller, address(perp), abi.encodeCall(Perp.openMaker, (maker2.params)));
        _openMakerPostconditions(maker2Ok, maker2Rd, maker2);
        if (!maker2Ok) return (0, 0, false);

        _fundAndApprove(taker.caller, address(perp), taker.params.margin);
        (bool takerOk, bytes memory takerRd) =
            _call(taker.caller, address(perp), abi.encodeCall(Perp.openTaker, (taker.params)));
        _openTakerPostconditions(takerOk, takerRd, taker);
        if (!takerOk) return (0, 0, false);

        makerId = abi.decode(makerRd, (uint256));
        takerId = abi.decode(takerRd, (uint256));
        ok = true;
    }
}
