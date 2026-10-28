// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { MIN_OPENING_MARGIN, MAX_TICK, TICK_SPACING } from "src/libraries/Constants.sol";
import {
    AdjustMakerParams,
    Maker,
    MoveMakerParams,
    AdjustTakerParams,
    OpenMakerParams,
    OpenTakerParams
} from "src/libraries/Structs.sol";
import { HandlerBase } from "./../HandlerBase.sol";

abstract contract PreconditionsPerp is HandlerBase {
    uint256 private constant CLOSE_MOD = 8;

    int24 private constant DEFAULT_TICK_LOWER = 36_870;
    int24 private constant DEFAULT_TICK_UPPER = 40_950;

    int24 private constant BAD_DEBT_TICK_LOWER = 38_700;
    int24 private constant BAD_DEBT_TICK_UPPER = 39_540;
    uint128 private constant BAD_DEBT_MAKER_LIQUIDITY = 335_000_000;
    uint128 private constant BAD_DEBT_MAKER_MARGIN = 100e6;
    uint128 private constant BAD_DEBT_TAKER_MARGIN = 10e6;
    int256 private constant BAD_DEBT_TAKER_PERP = 0.4e6;

    /// @dev Range menu keyed on rangeSeed so the physical-capacity reconciliation sees straddling,
    /// one-sided, shared-tick, and wide ranges instead of a single shape. All ticks are
    /// TICK_SPACING-aligned and inside the allowed band around the genesis price (~tick 39120).
    /// The last slot falls through to the raw fuzzed ticks, which roam the whole legal band.
    function _pickRange(
        uint256 rangeSeed,
        int24 tickLowerRaw,
        int24 tickUpperRaw
    )
        internal
        pure
        returns (int24 tickLower, int24 tickUpper)
    {
        uint256 choice = rangeSeed % 6;
        if (choice == 0) return (DEFAULT_TICK_LOWER, DEFAULT_TICK_UPPER); // straddle (~$40-$60)
        if (choice == 1) return (38_700, 39_540); // narrow straddle at the genesis price
        if (choice == 2) return (33_000, DEFAULT_TICK_LOWER); // below the genesis band
        if (choice == 3) return (DEFAULT_TICK_UPPER, 44_700); // above the genesis band
        if (choice == 4) return (33_000, 44_700); // wide straddle
        return _orderedTicks(tickLowerRaw, tickUpperRaw);
    }

    function _openMakerPreconditions(
        uint256 actorSeed,
        uint128 marginRaw,
        uint128 liquidityRaw,
        int24 tickLowerRaw,
        int24 tickUpperRaw,
        uint256 rangeSeed
    )
        internal
        returns (OpenMakerParams memory p)
    {
        caller = address(0);
        address actor = actors.pick(actorSeed);
        if (actor == address(0)) return p;

        (int24 tickLower, int24 tickUpper) = _pickRange(rangeSeed, tickLowerRaw, tickUpperRaw);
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

    function _adjustMakerPreconditions(
        uint256 posSeed,
        int128 marginDeltaRaw,
        int128 liquidityDeltaRaw
    )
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

    function _moveMakerPreconditions(
        uint256 posSeed,
        int24 lowerRaw,
        int24 upperRaw,
        uint128 liquidityRaw,
        int128 marginRaw,
        uint256 rangeSeed
    )
        internal
        returns (MoveMakerParams memory p)
    {
        (uint256 posId, address posOwner) = _requirePosition(posSeed);
        if (posOwner == address(0)) return p;
        Maker memory maker = perp.makerDetails(posId);
        if (maker.liquidity == 0) return p;
        (int24 lower, int24 upper) = _pickRange(rangeSeed, lowerRaw, upperRaw);
        if (lower == maker.tickLower && upper == maker.tickUpper) {
            if (upper <= MAX_TICK - TICK_SPACING) upper += TICK_SPACING;
            else lower -= TICK_SPACING;
        }
        int128 marginDelta = _boundMarginDelta(posId, marginRaw);
        if (marginDelta > 0) _fundAndApprove(posOwner, address(perp), uint128(marginDelta));
        caller = posOwner;
        p = MoveMakerParams(
            posId,
            lower,
            upper,
            uint128(_bound(uint256(liquidityRaw), 1e7, 5e8)),
            0,
            0,
            type(uint256).max,
            type(uint256).max,
            marginDelta,
            _deadline()
        );
    }

    function _liquidateMakerPreconditions(
        uint256 posSeed,
        uint256 recipientSeed,
        uint128 liquidityAmountRaw
    )
        internal
        returns (uint256 posId, address feeRecipient, uint128 amount)
    {
        (uint256 id, bool ok) = _requirePosId(posSeed);
        if (!ok) return (posId, feeRecipient, amount);
        return _liquidatePreconditions(posSeed, recipientSeed, liquidityAmountRaw, id, perp.makerDetails(id).liquidity);
    }

    function _backstopMakerPreconditions(
        uint256 posSeed,
        uint256 recipientSeed,
        uint128 marginRaw
    )
        internal
        returns (uint256 posId, uint128 marginIn, address positionRecipient)
    {
        return _backstopPreconditions(posSeed, recipientSeed, marginRaw);
    }

    function _openTakerPreconditions(
        uint256 actorSeed,
        uint128 marginRaw,
        int256 perpDeltaRaw
    )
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
            maxTotalFee: boundUSwapFee(perpDelta),
            deadline: _deadline()
        });
    }

    function _adjustTakerPreconditions(
        uint256 posSeed,
        int128 marginDeltaRaw,
        int256 perpDeltaRaw,
        bool reduceOnly
    )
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
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: reduce,
            deadline: _deadline()
        });
    }

    function _liquidateTakerPreconditions(
        uint256 posSeed,
        uint256 recipientSeed,
        uint128 perpAmountRaw
    )
        internal
        returns (uint256 posId, address feeRecipient, uint128 amount)
    {
        (uint256 id, bool ok) = _requirePosId(posSeed);
        if (!ok) return (posId, feeRecipient, amount);
        int256 amt0 = perp.positions(id).delta.amount0();
        uint128 full = uint128(uint256(amt0 < 0 ? -amt0 : amt0));
        return _liquidatePreconditions(posSeed, recipientSeed, perpAmountRaw, id, full);
    }

    function _backstopTakerPreconditions(
        uint256 posSeed,
        uint256 recipientSeed,
        uint128 marginRaw
    )
        internal
        returns (uint256 posId, uint128 marginIn, address positionRecipient)
    {
        return _backstopPreconditions(posSeed, recipientSeed, marginRaw);
    }

    function _donatePreconditions(uint128 amountRaw) internal returns (uint128 amount) {
        caller = address(0);
        amount = uint128(_bound(uint256(amountRaw), 0, 1000e6));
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

    function _createBadDebtScenarioPreconditions(
        uint256 actorSeed,
        uint256 recipientSeed
    )
        internal
        view
        returns (
            OpenMakerParams memory maker,
            OpenMakerParams memory maker2,
            OpenTakerParams memory taker,
            address liquidationFeeRecipient
        )
    {
        address makerOpener = actors.pick(actorSeed);
        address maker2Opener;
        address takerOpener;
        unchecked {
            maker2Opener = actors.pick(actorSeed + 2);
            takerOpener = actors.pick(actorSeed + 1);
        }
        liquidationFeeRecipient = actors.pick(recipientSeed);
        if (
            makerOpener == address(0) || maker2Opener == address(0) || takerOpener == address(0)
                || liquidationFeeRecipient == address(0)
        ) return (maker, maker2, taker, liquidationFeeRecipient);
        maker = _badDebtMaker(makerOpener);
        maker2 = _badDebtMaker(maker2Opener);
        taker = _badDebtTaker(takerOpener);
    }

    function _requirePosId(uint256 posSeed) private returns (uint256 posId, bool ok) {
        caller = address(0);
        (posId, ok) = store.pickPosition(posSeed);
        if (!ok) return (posId, ok);
        // Every position-targeting handler resolves its position here; backstops settle funding but never quote.
        _snapshotQuote(posId);
        _snapshotFunding(posId);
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
    )
        private
        returns (uint256 posId, address feeRecipient, uint128 amount)
    {
        feeRecipient = actors.pick(recipientSeed);
        if (feeRecipient == address(0)) return (posId, feeRecipient, amount);
        amount = full == 0 ? uint128(_bound(uint256(amountRaw), 1, 1e8)) : uint128(_bound(uint256(amountRaw), 1, full));
        caller = actors.pick(posSeed ^ recipientSeed);
        posId = id;
    }

    function _backstopPreconditions(
        uint256 posSeed,
        uint256 recipientSeed,
        uint128 marginRaw
    )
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
            maxTotalFee: boundUSwapFee(BAD_DEBT_TAKER_PERP),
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
