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

struct OpenMakerHandlerParams {
    address caller;
    OpenMakerParams params;
}

struct AdjustMakerHandlerParams {
    address caller;
    AdjustMakerParams params;
}

struct LiquidateMakerHandlerParams {
    address caller;
    uint256 posId;
    address liquidationFeeRecipient;
    uint128 liquidityAmount;
}

struct BackstopMakerHandlerParams {
    address caller;
    uint256 posId;
    uint128 marginIn;
    address positionRecipient;
}

struct OpenTakerHandlerParams {
    address caller;
    OpenTakerParams params;
}

struct AdjustTakerHandlerParams {
    address caller;
    AdjustTakerParams params;
}

struct LiquidateTakerHandlerParams {
    address caller;
    uint256 posId;
    address liquidationFeeRecipient;
    uint128 perpAmount;
}

struct BackstopTakerHandlerParams {
    address caller;
    uint256 posId;
    uint128 marginIn;
    address positionRecipient;
}

struct DonateHandlerParams {
    address caller;
    uint128 amount;
}

struct CollectFeesHandlerParams {
    address caller;
    address recipient;
}

struct TvlCapHandlerParams {
    address caller;
    uint256 newTvlCap;
}

struct BadDebtScenarioHandlerParams {
    OpenMakerHandlerParams maker;
    OpenMakerHandlerParams maker2;
    OpenTakerHandlerParams taker;
    address liquidationFeeRecipient;
}

struct BadDebtViaBackstopHandlerParams {
    OpenMakerHandlerParams maker;
    OpenMakerHandlerParams maker2;
    OpenTakerHandlerParams taker;
    address backstopper;
    address positionRecipient;
    uint128 marginIn;
}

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
    ) internal returns (OpenMakerHandlerParams memory p) {
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return p;

        (int24 tickLower, int24 tickUpper) = _orderedTicks(tickLowerRaw, tickUpperRaw);
        uint128 margin = uint128(_hbound(uint256(marginRaw), 200e6, 50_000e6));
        uint128 liquidity = uint128(_hbound(uint256(liquidityRaw), 1e7, 5e8));
        _fundAndApprove(actor, address(perp), margin);

        p.caller = actor;
        p.params = OpenMakerParams({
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
        returns (AdjustMakerHandlerParams memory p)
    {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return p;
        address posOwner = store.expectedOwner(posId);

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        int128 liquidityDelta;
        if (liquidity != 0 && posSeed % CLOSE_MOD == 0) {
            liquidityDelta = -int128(liquidity);
        } else if (liquidity != 0) {
            liquidityDelta = int128(_hboundInt(int256(liquidityDeltaRaw), -int256(uint256(liquidity)), 5e8));
        }

        int128 marginDelta = _boundMarginDelta(posId, marginDeltaRaw);
        if (marginDelta > 0) _fundAndApprove(posOwner, address(perp), uint256(uint128(marginDelta)));

        p.caller = posOwner;
        p.params = AdjustMakerParams({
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
        view
        returns (LiquidateMakerHandlerParams memory p)
    {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return p;
        address feeRecipient = actors.pick(recipientSeed);
        if (feeRecipient == address(0)) return p;

        uint128 liquidity = perp.makerDetails(posId).liquidity;
        uint128 amount = liquidity == 0
            ? uint128(_hbound(uint256(liquidityAmountRaw), 1, 1e8))
            : uint128(_hbound(uint256(liquidityAmountRaw), 1, liquidity));

        p.caller = actors.pick(posSeed ^ recipientSeed);
        p.posId = posId;
        p.liquidationFeeRecipient = feeRecipient;
        p.liquidityAmount = amount;
    }

    function _backstopMakerPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw)
        internal
        returns (BackstopMakerHandlerParams memory p)
    {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return p;
        address recipient = actors.pick(recipientSeed);
        address caller = actors.pick(recipientSeed ^ posSeed);
        if (recipient == address(0) || caller == address(0)) return p;

        uint128 marginIn = uint128(_hbound(uint256(marginRaw), 10e6, 500e6));
        _fundAndApprove(caller, address(perp), marginIn);

        p.caller = caller;
        p.posId = posId;
        p.marginIn = marginIn;
        p.positionRecipient = recipient;
    }

    function _openTakerPreconditions(uint256 actorSeed, uint128 marginRaw, int256 perpDeltaRaw)
        internal
        returns (OpenTakerHandlerParams memory p)
    {
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return p;

        uint128 margin = uint128(_hbound(uint256(marginRaw), MIN_OPENING_MARGIN * 2, 100e6));
        int256 perpDelta = _hboundInt(perpDeltaRaw, -0.3e6, 0.3e6);
        if (perpDelta == 0) perpDelta = 1;
        _fundAndApprove(actor, address(perp), margin);

        p.caller = actor;
        p.params = OpenTakerParams({
            holder: actor,
            margin: margin,
            perpDelta: perpDelta,
            amt1Limit: perpDelta > 0 ? type(uint256).max : 1,
            deadline: _deadline()
        });
    }

    function _adjustTakerPreconditions(uint256 posSeed, int128 marginDeltaRaw, int256 perpDeltaRaw, bool reduceOnly)
        internal
        returns (AdjustTakerHandlerParams memory p)
    {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return p;
        address posOwner = store.expectedOwner(posId);

        int256 perpDelta;
        bool reduce = reduceOnly;
        if (posSeed % CLOSE_MOD == 0) {
            perpDelta = -int256(perp.positions(posId).delta.amount0());
            reduce = true;
        } else {
            perpDelta = _hboundInt(perpDeltaRaw, -0.3e6, 0.3e6);
        }

        int128 marginDelta = _boundMarginDelta(posId, marginDeltaRaw);
        if (marginDelta > 0) _fundAndApprove(posOwner, address(perp), uint256(uint128(marginDelta)));

        p.caller = posOwner;
        p.params = AdjustTakerParams({
            posId: posId,
            marginDelta: marginDelta,
            perpDelta: perpDelta,
            amt1Limit: perpDelta > 0 ? type(uint256).max : 1,
            reduceOnly: reduce,
            deadline: _deadline()
        });
    }

    function _liquidateTakerPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 perpAmountRaw)
        internal
        view
        returns (LiquidateTakerHandlerParams memory p)
    {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return p;
        address feeRecipient = actors.pick(recipientSeed);
        if (feeRecipient == address(0)) return p;

        int256 amt0 = perp.positions(posId).delta.amount0();
        uint128 full = uint128(uint256(amt0 < 0 ? -amt0 : amt0));
        uint128 amount = full == 0
            ? uint128(_hbound(uint256(perpAmountRaw), 1, 1e8))
            : uint128(_hbound(uint256(perpAmountRaw), 1, full));

        p.caller = actors.pick(posSeed ^ recipientSeed);
        p.posId = posId;
        p.liquidationFeeRecipient = feeRecipient;
        p.perpAmount = amount;
    }

    function _backstopTakerPreconditions(uint256 posSeed, uint256 recipientSeed, uint128 marginRaw)
        internal
        returns (BackstopTakerHandlerParams memory p)
    {
        (uint256 posId, bool ok) = store.pickPosition(posSeed);
        if (!ok) return p;
        address recipient = actors.pick(recipientSeed);
        address caller = actors.pick(recipientSeed ^ posSeed);
        if (recipient == address(0) || caller == address(0)) return p;

        uint128 marginIn = uint128(_hbound(uint256(marginRaw), 10e6, 500e6));
        _fundAndApprove(caller, address(perp), marginIn);

        p.caller = caller;
        p.posId = posId;
        p.marginIn = marginIn;
        p.positionRecipient = recipient;
    }

    function _donatePreconditions(uint128 amountRaw) internal returns (DonateHandlerParams memory p) {
        uint128 amount = uint128(_hbound(uint256(amountRaw), 0, 1_000e6));
        if (amount == 0) return p;
        address actor = actors.pick(0);
        if (actor == address(0)) return p;
        _fundAndApprove(actor, address(perp), amount);
        p.caller = actor;
        p.amount = amount;
    }

    function _collectFeesPreconditions(address caller, uint256 recipientSeed)
        internal
        view
        returns (CollectFeesHandlerParams memory p)
    {
        address recipient = actors.pick(recipientSeed);
        if (recipient == address(0)) return p;
        p.caller = caller;
        p.recipient = recipient;
    }

    function _lowerTvlCapPreconditions(uint256 capSeed) internal view returns (TvlCapHandlerParams memory p) {
        uint256 tvlCap = perp.tvlCap();
        uint256 accounted = perp.accountedTvl();
        if (tvlCap == 0 || accounted > tvlCap - 1) return p;
        p.caller = FEE_RECIPIENT;
        p.newTvlCap = _hbound(capSeed, accounted, tvlCap - 1);
    }

    function _setTvlCapPreconditions(uint256 capSeed) internal view returns (TvlCapHandlerParams memory p) {
        uint256 tvlCap = perp.tvlCap();
        uint256 accounted = perp.accountedTvl();
        if (tvlCap > type(uint256).max - 250_000e6) return p;
        uint256 lo = accounted > tvlCap ? tvlCap : accounted;
        p.caller = governor;
        p.newTvlCap = _hbound(capSeed, lo, tvlCap + 250_000e6);
    }

    /// @dev Two in-band makers (so full-liq of one does not drop capacity below OI) plus a long taker.
    /// Funding is deferred to the handler so aliased actors are topped up after each open.
    function _createBadDebtScenarioPreconditions(uint256 actorSeed, uint256 recipientSeed)
        internal
        view
        returns (BadDebtScenarioHandlerParams memory p)
    {
        address makerOpener = actors.pick(actorSeed);
        address maker2Opener = actors.pick(actorSeed + 2);
        address takerOpener = actors.pick(actorSeed + 1);
        address feeRecipient = actors.pick(recipientSeed);
        if (
            makerOpener == address(0) || maker2Opener == address(0) || takerOpener == address(0)
                || feeRecipient == address(0)
        ) return p;

        p.maker = _badDebtMaker(makerOpener);
        p.maker2 = _badDebtMaker(maker2Opener);
        p.taker = _badDebtTaker(takerOpener);
        p.liquidationFeeRecipient = feeRecipient;
    }

    /// @dev Two makers for capacity, then a 0.4e6 long. Backstop margin is sized to clear 5% liq MR
    /// after an index-halving mark PnL; the handler funds the backstopper after the open.
    function _createBadDebtViaBackstopPreconditions(uint256 actorSeed, uint256 backstopperSeed, uint256 recipientSeed)
        internal
        view
        returns (BadDebtViaBackstopHandlerParams memory p)
    {
        address makerOpener = actors.pick(actorSeed);
        address maker2Opener = actors.pick(actorSeed + 2);
        address takerOpener = actors.pick(actorSeed + 1);
        address backstopper = actors.pick(backstopperSeed);
        address recipient = actors.pick(recipientSeed);
        if (
            makerOpener == address(0) || maker2Opener == address(0) || takerOpener == address(0)
                || backstopper == address(0) || recipient == address(0)
        ) return p;

        p.maker = _badDebtMaker(makerOpener);
        p.maker2 = _badDebtMaker(maker2Opener);
        p.taker = _badDebtTaker(takerOpener);
        p.backstopper = backstopper;
        p.positionRecipient = recipient;
        p.marginIn = BAD_DEBT_BACKSTOP_MARGIN;
    }

    function _badDebtMaker(address opener) private view returns (OpenMakerHandlerParams memory p) {
        p.caller = opener;
        p.params = OpenMakerParams({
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

    function _badDebtTaker(address opener) private view returns (OpenTakerHandlerParams memory p) {
        p.caller = opener;
        p.params = OpenTakerParams({
            holder: opener,
            margin: BAD_DEBT_TAKER_MARGIN,
            perpDelta: BAD_DEBT_TAKER_PERP,
            amt1Limit: type(uint256).max,
            deadline: _deadline()
        });
    }

    function _boundMarginDelta(uint256 posId, int128 marginDeltaRaw) internal view returns (int128) {
        int256 bounded = _hboundInt(int256(marginDeltaRaw), -50e6, 50e6);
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
