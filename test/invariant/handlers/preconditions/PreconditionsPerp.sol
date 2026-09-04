// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {HandlerBase} from "../HandlerBase.sol";
import {MIN_OPENING_MARGIN} from "../../../../src/libraries/Constants.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    OpenMakerParams,
    OpenTakerParams
} from "../../../../src/libraries/Structs.sol";

abstract contract PreconditionsPerp is HandlerBase {
    uint256 private constant CLOSE_MOD = 8;

    /// @dev Tight in-band range around the $50 start tick. 100e6 margin at 100% maker init MR
    /// covers ~1x notional of 335e6 liquidity.
    int24 private constant BAD_DEBT_TICK_LOWER = 38700;
    int24 private constant BAD_DEBT_TICK_UPPER = 39540;
    uint128 private constant BAD_DEBT_MAKER_LIQUIDITY = 335000000;
    uint128 private constant BAD_DEBT_MAKER_MARGIN = 100e6;
    /// @dev 0.4e6 long at index 50 is ~20e6 notional; 10e6 margin clears 10% taker init MR after fees.
    uint128 private constant BAD_DEBT_TAKER_MARGIN = 10e6;
    int256 private constant BAD_DEBT_TAKER_PERP = 0.4e6;
    /// @dev Restores a post-crash long (~-10e6 mark PnL on 0.4e6) to the 5% liq MR floor.
    uint128 private constant BAD_DEBT_BACKSTOP_MARGIN = 100e6;

    function _openMakerPreconditions(
        uint256 actorSeed,
        uint128 marginRaw,
        uint128 liquidityRaw,
        int24 tickLowerRaw,
        int24 tickUpperRaw
    ) internal returns (OpenMakerParams memory p) {
        caller = address(0);
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return p;

        (int24 tickLower, int24 tickUpper) = _orderedTicks(tickLowerRaw, tickUpperRaw);
        uint128 margin = uint128(_bound(uint256(marginRaw), 200e6, 50_000e6));
        uint128 liquidity = uint128(_bound(uint256(liquidityRaw), 1e7, 5e8));
        _fundAndApprove(actor, address(perp), margin);

        caller = actor;
        p = OpenMakerParams({
            holder: actor,
            margin: margin,
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            maxAmt0In: type(uint256).max,
            maxAmt1In: type(uint256).max,
            deadline: _deadline()
        });
    }

    function _adjustMakerPreconditions(uint256 posSeed, int128 marginDeltaRaw, int128 liquidityDeltaRaw)
        internal
        returns (AdjustMakerParams memory p)
    {
        (uint256 posId, address posOwner) = _requirePosition(posSeed);
        if (posOwner == address(0)) return p;

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        int128 liquidityDelta;
        if (liquidity != 0 && posSeed % CLOSE_MOD == 0) {
            liquidityDelta = -int128(liquidity);
        } else if (liquidity != 0) {
            liquidityDelta = int128(_bound(int256(liquidityDeltaRaw), -int256(uint256(liquidity)), 5e8));
        }

        int128 marginDelta = _boundMarginDelta(posId, marginDeltaRaw);
        if (marginDelta > 0) _fundAndApprove(posOwner, address(perp), uint256(uint128(marginDelta)));

        caller = posOwner;
        p = AdjustMakerParams({
            posId: posId,
            marginDelta: marginDelta,
            liquidityDelta: liquidityDelta,
            amt0Limit: liquidityDelta < 0 ? 0 : type(uint256).max,
            amt1Limit: liquidityDelta < 0 ? 0 : type(uint256).max,
            deadline: _deadline()
        });
    }

    function _liquidateMakerPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 liquidityAmountRaw)
        internal
        returns (uint256 posId, address feeRecipient, uint128 amount)
    {
        (uint256 id, bool ok) = _requirePosId(posSeed);
        if (!ok) return (posId, feeRecipient, amount);
        return _liquidatePreconditions(posSeed, recipientSeed, liquidityAmountRaw, id, perp.makerDetails(id).liquidity);
    }

    function _backstopMakerPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw)
        internal
        returns (uint256 posId, uint128 marginIn, address positionRecipient)
    {
        return _backstopPreconditions(posSeed, recipientSeed, marginRaw);
    }

    function _openTakerPreconditions(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw)
        internal
        returns (OpenTakerParams memory p)
    {
        caller = address(0);
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return p;

        uint128 margin = uint128(_bound(uint256(marginRaw), MIN_OPENING_MARGIN * 2, 100e6));
        int256 perpDelta = _bound(perpDeltaRaw, -0.3e6, 0.3e6);
        if (perpDelta == 0) perpDelta = 1;
        _fundAndApprove(actor, address(perp), margin);

        caller = actor;
        p = OpenTakerParams({
            holder: actor,
            margin: margin,
            perpDelta: perpDelta,
            amt1Limit: _takerAmt1Limit(perpDelta),
            deadline: _deadline()
        });
    }

    function _adjustTakerPreconditions(uint256 posSeed, int128 marginDeltaRaw, int256 perpDeltaRaw, bool reduceOnly)
        internal
        returns (AdjustTakerParams memory p)
    {
        (uint256 posId, address posOwner) = _requirePosition(posSeed);
        if (posOwner == address(0)) return p;

        int256 perpDelta;
        bool reduce = reduceOnly;
        if (posSeed % CLOSE_MOD == 0) {
            perpDelta = -int256(perp.positions(posId).delta.amount0());
            reduce = true;
        } else {
            perpDelta = _bound(perpDeltaRaw, -0.3e6, 0.3e6);
        }

        int128 marginDelta = _boundMarginDelta(posId, marginDeltaRaw);
        if (marginDelta > 0) _fundAndApprove(posOwner, address(perp), uint256(uint128(marginDelta)));

        caller = posOwner;
        p = AdjustTakerParams({
            posId: posId,
            marginDelta: marginDelta,
            perpDelta: perpDelta,
            amt1Limit: _takerAmt1Limit(perpDelta),
            reduceOnly: reduce,
            deadline: _deadline()
        });
    }

    function _liquidateTakerPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 perpAmountRaw)
        internal
        returns (uint256 posId, address feeRecipient, uint128 amount)
    {
        (uint256 id, bool ok) = _requirePosId(posSeed);
        if (!ok) return (posId, feeRecipient, amount);
        int256 amt0 = perp.positions(id).delta.amount0();
        uint128 full = uint128(uint256(amt0 < 0 ? -amt0 : amt0));
        return _liquidatePreconditions(posSeed, recipientSeed, perpAmountRaw, id, full);
    }

    function _backstopTakerPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw)
        internal
        returns (uint256 posId, uint128 marginIn, address positionRecipient)
    {
        return _backstopPreconditions(posSeed, recipientSeed, marginRaw);
    }

    function _donatePreconditions(uint128 amountRaw) internal returns (uint128 amount) {
        caller = address(0);
        amount = uint128(_bound(uint256(amountRaw), 0, 1_000e6));
        if (amount == 0) return amount;
        address actor = actors.pick(0);
        if (actor == address(0)) return 0;
        _fundAndApprove(actor, address(perp), amount);
        caller = actor;
    }

    function _collectFeesPreconditions(address collector, uint256 recipientSeed) internal returns (address recipient) {
        caller = address(0);
        recipient = actors.pick(recipientSeed);
        if (recipient == address(0)) return recipient;
        caller = collector;
    }

    function _lowerTvlCapPreconditions(uint256 capSeed) internal returns (uint256 newTvlCap) {
        caller = address(0);
        uint256 tvlCap = perp.tvlCap();
        uint256 accounted = perp.accountedTvl();
        if (tvlCap == 0 || accounted > tvlCap - 1) return newTvlCap;
        caller = FEE_RECIPIENT;
        newTvlCap = _bound(capSeed, accounted, tvlCap - 1);
    }

    function _setTvlCapPreconditions(uint256 capSeed) internal returns (uint256 newTvlCap) {
        caller = address(0);
        uint256 tvlCap = perp.tvlCap();
        uint256 accounted = perp.accountedTvl();
        if (tvlCap > type(uint256).max - 250_000e6) return newTvlCap;
        uint256 lo = accounted > tvlCap ? tvlCap : accounted;
        caller = governor;
        newTvlCap = _bound(capSeed, lo, tvlCap + 250_000e6);
    }

    /// @dev Two in-band makers (so full-liq of one does not drop capacity below OI) plus a long taker.
    /// Funding is deferred to the handler so aliased actors are topped up after each open.
    function _createBadDebtScenarioPreconditions(uint256 actorSeed, uint256 recipientSeed)
        internal
        view
        returns (
            OpenMakerParams memory maker,
            OpenMakerParams memory maker2,
            OpenTakerParams memory taker,
            address liquidationFeeRecipient
        )
    {
        (address makerOpener, address maker2Opener, address takerOpener, bool ok) = _badDebtOpeners(actorSeed);
        liquidationFeeRecipient = actors.pick(recipientSeed);
        if (!ok || liquidationFeeRecipient == address(0)) return (maker, maker2, taker, liquidationFeeRecipient);
        (maker, maker2, taker) = _badDebtBook(makerOpener, maker2Opener, takerOpener);
    }

    /// @dev Two makers for capacity, then a 0.4e6 long. Backstop margin is sized to clear 5% liq MR
    /// after an index-halving mark PnL; the handler funds the backstopper after the open.
    function _createBadDebtViaBackstopPreconditions(uint256 actorSeed, uint256 backstopperSeed, uint256 recipientSeed)
        internal
        view
        returns (
            OpenMakerParams memory maker,
            OpenMakerParams memory maker2,
            OpenTakerParams memory taker,
            address backstopper,
            address positionRecipient,
            uint128 marginIn
        )
    {
        (address makerOpener, address maker2Opener, address takerOpener, bool ok) = _badDebtOpeners(actorSeed);
        backstopper = actors.pick(backstopperSeed);
        positionRecipient = actors.pick(recipientSeed);
        if (!ok || backstopper == address(0) || positionRecipient == address(0)) {
            return (maker, maker2, taker, backstopper, positionRecipient, marginIn);
        }
        (maker, maker2, taker) = _badDebtBook(makerOpener, maker2Opener, takerOpener);
        marginIn = BAD_DEBT_BACKSTOP_MARGIN;
    }

    function _requirePosId(uint256 posSeed) private returns (uint256 posId, bool ok) {
        caller = address(0);
        (posId, ok) = store.pickPosition(posSeed);
    }

    function _requirePosition(uint256 posSeed) private returns (uint256 posId, address posOwner) {
        bool ok;
        (posId, ok) = _requirePosId(posSeed);
        if (!ok) return (posId, posOwner);
        posOwner = store.expectedOwner(posId);
    }

    function _liquidatePreconditions(
        uint256 posSeed,
        uint256 recipientSeed,
        uint128 amountRaw,
        uint256 id,
        uint128 full
    ) private returns (uint256 posId, address feeRecipient, uint128 amount) {
        feeRecipient = actors.pick(recipientSeed);
        if (feeRecipient == address(0)) return (posId, feeRecipient, amount);
        amount = full == 0 ? uint128(_bound(uint256(amountRaw), 1, 1e8)) : uint128(_bound(uint256(amountRaw), 1, full));
        caller = actors.pick(posSeed ^ recipientSeed);
        posId = id;
    }

    function _backstopPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw)
        private
        returns (uint256 posId, uint128 marginIn, address positionRecipient)
    {
        (uint256 id, bool ok) = _requirePosId(posSeed);
        if (!ok) return (posId, marginIn, positionRecipient);
        positionRecipient = actors.pick(recipientSeed);
        address backstopper = actors.pick(recipientSeed ^ posSeed);
        if (positionRecipient == address(0) || backstopper == address(0)) {
            return (posId, marginIn, positionRecipient);
        }

        marginIn = uint128(_bound(uint256(marginRaw), 10e6, 500e6));
        _fundAndApprove(backstopper, address(perp), marginIn);
        caller = backstopper;
        posId = id;
    }

    function _badDebtOpeners(uint256 actorSeed)
        private
        view
        returns (address makerOpener, address maker2Opener, address takerOpener, bool ok)
    {
        makerOpener = actors.pick(actorSeed);
        maker2Opener = actors.pick(actorSeed + 2);
        takerOpener = actors.pick(actorSeed + 1);
        ok = makerOpener != address(0) && maker2Opener != address(0) && takerOpener != address(0);
    }

    function _badDebtBook(address makerOpener, address maker2Opener, address takerOpener)
        private
        view
        returns (OpenMakerParams memory maker, OpenMakerParams memory maker2, OpenTakerParams memory taker)
    {
        maker = _badDebtMaker(makerOpener);
        maker2 = _badDebtMaker(maker2Opener);
        taker = _badDebtTaker(takerOpener);
    }

    function _badDebtMaker(address opener) private view returns (OpenMakerParams memory p) {
        p = OpenMakerParams({
            holder: opener,
            margin: BAD_DEBT_MAKER_MARGIN,
            tickLower: BAD_DEBT_TICK_LOWER,
            tickUpper: BAD_DEBT_TICK_UPPER,
            liquidity: BAD_DEBT_MAKER_LIQUIDITY,
            maxAmt0In: type(uint256).max,
            maxAmt1In: type(uint256).max,
            deadline: _deadline()
        });
    }

    function _badDebtTaker(address opener) private view returns (OpenTakerParams memory p) {
        p = OpenTakerParams({
            holder: opener,
            margin: BAD_DEBT_TAKER_MARGIN,
            perpDelta: BAD_DEBT_TAKER_PERP,
            amt1Limit: type(uint256).max,
            deadline: _deadline()
        });
    }

    function _takerAmt1Limit(int256 perpDelta) private pure returns (uint256) {
        return perpDelta > 0 ? type(uint256).max : 1;
    }

    function _boundMarginDelta(uint256 posId, int128 marginDeltaRaw) internal view returns (int128) {
        int256 bounded = _bound(int256(marginDeltaRaw), -50e6, 50e6);
        if (bounded > 0) return int128(bounded);
        if (bounded == 0) return 0;
        uint128 margin = perp.positions(posId).margin;
        if (margin <= MIN_OPENING_MARGIN) return 0;
        uint256 maxWithdraw = uint256(margin) - MIN_OPENING_MARGIN;
        uint256 mag = uint256(-bounded);
        if (mag > maxWithdraw) mag = maxWithdraw;
        if (mag == 0) return 0;
        return -int128(uint128(mag));
    }
}
