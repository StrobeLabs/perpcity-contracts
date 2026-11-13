// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import {
    USDC,
    POOL_MANAGER,
    E6,
    Q96,
    MAX_PROTOCOL_FEE,
    MIN_SWAP_SQRT_PRICE,
    MAX_SWAP_SQRT_PRICE
} from "src/libraries/Constants.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    BitmapCache,
    FeeFund,
    Maker,
    MoveMakerParams,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    Position,
    PositionPreview,
    PricePair,
    SolvencyState
} from "src/libraries/Structs.sol";
import { Setup } from "./../Setup.sol";

/// @dev Log-free observations for both Echidna and Foundry. Wallet balances measure actual exits; a shadow of
/// the nominal action, preview settlement and V4 principal deltas predicts insurance/debt flows.
abstract contract FlowAccounting is Setup {
    using FixedPointMathLib for uint256;

    bool internal flowMismatch;

    /// @notice Isolate observation errors so a shadow-model revert cannot roll back a successful market action.
    /// @dev Only callable by this harness; Echidna targets the explicitly whitelisted action handlers.
    function checkFlow(Flow memory flow) external {
        require(msg.sender == address(this), "self only");
        _afterFlow(flow);
    }

    struct Flow {
        bytes4 selector;
        uint256 posId;
        uint256 amount;
        int128 marginDelta;
        int128 liquidityDelta;
        uint256 ingress;
        uint256 wallets;
        uint256 claim0;
        uint256 claim1;
        int24 tick;
        uint160 sqrtPrice;
        uint128 liquidity;
        Position position;
        Maker maker;
        PositionPreview preview;
        uint256 margin;
        uint256 debt;
        uint256 insurance;
        uint256 creatorFees;
        uint256 protocolFees;
        uint24 cFeeRate;
        uint24 insFeeRate;
    }

    struct LiquidationTerms {
        int256 a0;
        int256 a1;
        uint256 remainingLiquidity;
        uint256 value;
        int256 pnl;
        uint256 nominalFee;
        int256 equity;
        uint256 fee;
        bool fullClose;
    }

    function _wallets() internal view returns (uint256 sum) {
        for (uint256 i; i < 4; ++i) {
            sum += SafeTransferLib.balanceOf(USDC, actors.pick(i));
        }
        sum += SafeTransferLib.balanceOf(USDC, owner);
        sum += SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT);
    }

    // Keep the flow classification and settlement cases together in this test oracle.
    // solhint-disable-next-line code-complexity
    function _beforeFlow(address target, bytes memory data) internal view returns (Flow memory f) {
        f.wallets = _wallets();
        if (target != address(perp)) return f;
        f.selector = bytes4(data);
        bytes memory args = new bytes(data.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = data[i + 4];
        }
        if (f.selector == IPerp.openMaker.selector) {
            f.ingress = abi.decode(args, (OpenMakerParams)).margin;
        } else if (f.selector == IPerp.openTaker.selector) {
            f.ingress = abi.decode(args, (OpenTakerParams)).margin;
        } else if (f.selector == IPerp.adjustMaker.selector) {
            AdjustMakerParams memory p = abi.decode(args, (AdjustMakerParams));
            (f.posId, f.marginDelta, f.liquidityDelta) = (p.posId, p.marginDelta, p.liquidityDelta);
        } else if (f.selector == IPerp.moveMaker.selector) {
            MoveMakerParams memory p = abi.decode(args, (MoveMakerParams));
            (f.posId, f.marginDelta) = (p.posId, p.marginDelta);
        } else if (f.selector == IPerp.adjustTaker.selector) {
            AdjustTakerParams memory p = abi.decode(args, (AdjustTakerParams));
            (f.posId, f.marginDelta) = (p.posId, p.marginDelta);
        } else if (f.selector == IPerp.liquidateMaker.selector || f.selector == IPerp.liquidateTaker.selector) {
            (f.posId,, f.amount) = abi.decode(args, (uint256, address, uint128));
        } else if (f.selector == IPerp.backstopMaker.selector || f.selector == IPerp.backstopTaker.selector) {
            (f.posId, f.ingress,,) = abi.decode(args, (uint256, uint128, address, uint64));
        } else if (f.selector == IPerp.donate.selector) {
            f.ingress = abi.decode(args, (uint128));
        }
        if (f.marginDelta > 0) f.ingress = uint128(f.marginDelta);
        if (f.posId != 0) {
            f.position = perp.positions(f.posId);
            f.maker = perp.makerDetails(f.posId);
            try perp.previewPosition(f.posId) returns (PositionPreview memory pv) {
                f.preview = pv;
            } catch { } // The corresponding write cannot succeed with an unreadable observation.
        }
        (f.tick, f.sqrtPrice,, f.liquidity) = perp.poolState();
        (f.cFeeRate, f.insFeeRate,) = perp.modules().fees.fees(f.liquidity, PricePair(0, 0), PricePair(0, 0));
        f.claim0 = POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId());
        f.claim1 = POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
        SolvencyState memory s = perp.solvencyState();
        FeeFund memory fees = perp.feeFund();
        (f.margin, f.debt, f.insurance) = (s.totalMargin, s.badDebt, fees.insurance);
        (f.creatorFees, f.protocolFees) = (fees.creatorFees, fees.protocolFees);
    }

    // Keep the flow classification and settlement cases together in this test oracle.
    // solhint-disable-next-line code-complexity
    function _afterFlow(Flow memory f) internal {
        uint256 fundedWallets = _wallets() + f.ingress;
        if (fundedWallets < f.wallets) flowMismatch = true;
        else store.recordUsdcOut(fundedWallets - f.wallets);
        if (f.selector == bytes4(0)) return;

        int256 d0 = int256(POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId())) - int256(f.claim0);
        int256 d1 = int256(POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId())) - int256(f.claim1);
        bool swap = f.selector == IPerp.openTaker.selector || f.selector == IPerp.adjustTaker.selector
            || f.selector == IPerp.liquidateTaker.selector;
        if (f.selector == IPerp.donate.selector) {
            uint256 remaining = _insuranceIn(f, f.ingress);
            f.margin += f.ingress - remaining;
        } else {
            f.margin += f.ingress;
        }

        // Fee-fund side effects of the swap/reserve run immediately (matching accrueSwapFees /
        // realizeReserve), but totalMargin debits are deferred so liquidations can credit consumed
        // insurance first — the same order as liquidateTaker's accountBadDebt → removeSwapFees →
        // removeReserve.
        uint256 swapFees;
        uint256 feeMarginDebit;
        if (swap && d0 != 0) {
            // A taker flip closes to zero, then opens, as two swaps that each round and haircut their own fees. Only
            // the open swap's quote stays on the position.
            int256 oldPerp = f.position.delta.amount0();
            int256 newPerp = oldPerp + d0;
            bool flip = f.selector == IPerp.adjustTaker.selector && oldPerp != 0 && newPerp != 0
                && (oldPerp < 0) != (newPerp < 0);
            int256 openQuote = flip ? int256(perp.positions(f.posId).delta.amount1()) : int256(0);
            (swapFees, feeMarginDebit) = _swapFees(f, _abs(d1 - openQuote));
            if (flip) {
                // The close leg's claims leave totalMargin before the open leg haircuts against it.
                f.margin -= feeMarginDebit;
                feeMarginDebit = 0;
            }
            (uint256 openFees, uint256 openDebit) = _swapFees(f, _abs(openQuote));
            swapFees += openFees + _lpFee(f);
            feeMarginDebit += openDebit;
        }

        uint256 reserveMarginDebit;
        bool realizesReserve = f.selector == IPerp.adjustTaker.selector || f.selector == IPerp.liquidateTaker.selector
            || f.selector == IPerp.backstopTaker.selector;
        if (realizesReserve && f.preview.pendingReserveUtil != 0) {
            reserveMarginDebit = _insuranceIn(f, f.preview.pendingReserveUtil);
        }

        bool isLiq = f.selector == IPerp.liquidateMaker.selector || f.selector == IPerp.liquidateTaker.selector;
        if (isLiq) {
            _liquidationFlow(f, d0, d1, swapFees, feeMarginDebit, reserveMarginDebit);
        } else {
            f.margin -= feeMarginDebit;
            f.margin -= reserveMarginDebit;
            if (f.selector == IPerp.adjustMaker.selector || f.selector == IPerp.adjustTaker.selector) {
                if (f.marginDelta < 0) _payout(f, uint256(-int256(f.marginDelta)));
                bool removed = f.maker.liquidity == 0 || int256(uint256(f.maker.liquidity)) + f.liquidityDelta == 0;
                if (removed && int256(f.position.delta.amount0()) + d0 == 0) {
                    int256 equity =
                        f.preview.settledMargin + f.marginDelta - int256(swapFees) + f.position.delta.amount1() + d1;
                    if (equity < 0) flowMismatch = true;
                    else _payout(f, uint256(equity));
                }
            } else if (f.selector == IPerp.moveMaker.selector) {
                if (f.marginDelta < 0) _payout(f, uint256(-int256(f.marginDelta)));
            } else if (f.selector == IPerp.collectCreatorFees.selector) {
                f.creatorFees = 0;
            } else if (f.selector == IPerp.collectProtocolFees.selector) {
                f.protocolFees = 0;
            }
        }

        SolvencyState memory actual = perp.solvencyState();
        FeeFund memory fees = perp.feeFund();
        if (
            f.debt != actual.badDebt || f.margin != actual.totalMargin || f.insurance != fees.insurance
                || f.creatorFees != fees.creatorFees || f.protocolFees != fees.protocolFees
        ) flowMismatch = true;
    }

    function _liquidationFlow(
        Flow memory f,
        int256 d0,
        int256 d1,
        uint256 swapFees,
        uint256 feeMarginDebit,
        uint256 reserveMarginDebit
    )
        private
    {
        LiquidationTerms memory t;
        t.a0 = int256(f.position.delta.amount0()) + d0;
        t.a1 = int256(f.position.delta.amount1()) + d1;
        t.remainingLiquidity = f.maker.liquidity == 0 ? 0 : f.maker.liquidity - f.amount;
        _valueLiquidation(f, t);
        t.equity = f.preview.settledMargin - int256(swapFees) + t.pnl;
        // A full taker liquidation closes even if it writes off an unfilled remainder (valued in pnl).
        t.fullClose = f.maker.liquidity == 0
            ? f.amount == _abs(f.position.delta.amount0())
            : t.remainingLiquidity == 0 && t.a0 == 0;
        t.fee = f.maker.liquidity == 0 ? _takerLiqFee(f, t) : t.nominalFee.min(f.preview.payableLiqFee);
        if (t.fullClose && t.equity < 0) _realizeDeficit(f, uint256(-t.equity));
        f.margin -= feeMarginDebit;
        f.margin -= reserveMarginDebit;
        if (t.fullClose && t.equity >= 0) _payout(f, uint256(t.equity) - t.fee);
        _payout(f, t.fee);
    }

    function _valueLiquidation(Flow memory f, LiquidationTerms memory t) private view {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(f.maker.tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(f.maker.tickUpper);
        (t.value, t.pnl) = logic.valPnl(
            toBalanceDelta(int128(t.a0), int128(t.a1)),
            f.sqrtPrice,
            sqrtLower,
            sqrtUpper,
            uint128(t.remainingLiquidity),
            f.preview.markPrice
        );
        uint256 feeBase = f.maker.liquidity == 0
            ? f.amount.fullMulDiv(f.preview.markPrice, Q96)
            : logic.makerMarkLiqFeeBase(
                f.position.delta, sqrtLower, sqrtUpper, f.maker.liquidity, uint128(f.amount), f.preview.markPrice
            );
        t.nominalFee = feeBase.fullMulDiv(perp.modules().fees.liqFee(), E6);
    }

    function _takerLiqFee(Flow memory f, LiquidationTerms memory t) private view returns (uint256) {
        // Production PriceImpact keys off the mark, so the zero spots match the band liquidateTaker reserved.
        Modules memory modules = perp.modules();
        uint256 reserve;
        // A full close, including a short whose unfilled remainder is written off at mark, reserves nothing.
        if (!t.fullClose) {
            (uint256 sqrtMin, uint256 sqrtMax) = modules.priceImpact.sqrtPriceBounds(0, 0, 0, 0, f.preview.markPrice);
            reserve = logic.takerCloseReserve(
                int128(t.a0), t.value, sqrtMin, sqrtMax, modules.fees.maxSwapFee() + MAX_PROTOCOL_FEE
            );
        }
        return logic.capLiqFee(t.nominalFee, t.equity - int256(reserve));
    }

    function _realizeDeficit(Flow memory f, uint256 deficit) private {
        uint256 consumed = deficit.min(f.insurance);
        store.recordRealization(deficit, consumed);
        f.insurance -= consumed;
        f.margin += consumed;
        f.debt += deficit - consumed;
    }

    /// @dev One swap's protocol, creator, and insurance fees, applied to the fee fund and debt in accrueSwapFees order.
    /// Returns the fees and the part that leaves totalMargin.
    function _swapFees(Flow memory f, uint256 volume) private returns (uint256 fees, uint256 marginDebit) {
        uint256 protocol = volume.fullMulDivUp(perp.protocolFee(), E6);
        uint256 creator = volume.fullMulDivUp(f.cFeeRate, E6);
        uint256 insurance = volume.fullMulDivUp(f.insFeeRate, E6);
        uint256 liveFees = _haircut(f, protocol + creator);
        uint256 liveProtocol = protocol + creator == 0 ? 0 : liveFees.fullMulDiv(protocol, protocol + creator);
        f.protocolFees += liveProtocol;
        f.creatorFees += liveFees - liveProtocol;
        uint256 liveInsurance = _insuranceIn(f, insurance);
        store.addInsuranceIn(insurance);
        return (protocol + creator + insurance, liveFees + liveInsurance);
    }

    function _haircut(Flow memory f, uint256 amount) private returns (uint256) {
        if (amount == 0 || f.debt == 0) return amount;
        uint256 repaid = amount.fullMulDivUp(f.debt, f.margin + f.debt).min(f.debt);
        f.debt -= repaid;
        store.addRepaid(repaid);
        return amount - repaid;
    }

    function _insuranceIn(Flow memory f, uint256 amount) private pure returns (uint256 reserve) {
        uint256 repaid = amount.min(f.debt);
        f.debt -= repaid;
        reserve = amount - repaid;
        f.insurance += reserve;
    }

    function _payout(Flow memory f, uint256 amount) private {
        f.margin -= _haircut(f, amount);
    }

    /// @dev Returns the unfilled base amount and the rounding allowance for buys. Native V4 fees must be zero.
    function _unfilledClose(bool sell, uint256 amount) internal view returns (uint256 remaining, uint256 rounding) {
        remaining = amount;
        if (remaining == 0) return (0, 0);
        (int24 tick, uint160 price,, uint128 liquidity) = perp.poolState();
        uint160 limit = sell ? MIN_SWAP_SQRT_PRICE : MAX_SWAP_SQRT_PRICE;
        while (price != limit) {
            (int24 next, bool initialized) =
                logic.nextInitializedTickWithinOneWord(perp.poolId(), tick, sell, BitmapCache(0, 0));
            uint160 target = TickMath.getSqrtPriceAtTick(next);
            if (sell ? target < limit : target > limit) target = limit;
            uint256 base = SqrtPriceMath.getAmount0Delta(price, target, liquidity, sell);
            if (base >= remaining) return (0, 0);
            remaining -= base;
            if (!sell && liquidity != 0 && price != target) ++rounding;
            price = target;
            if (price == limit) break;
            (tick, liquidity) = _crossTick(next, initialized, sell, liquidity);
        }
        if (!sell) rounding += SqrtPriceMath.getAmount0Delta(limit, limit + 1, liquidity, true);
    }

    /// @dev Calculate LP fees for each V4 swap step, including empty bitmap-word boundaries.
    /// Each step uses the liquidity before crossing the tick.
    function _lpFee(Flow memory f) private view returns (uint256 fee) {
        (int24 endTick, uint160 endSqrt,,) = perp.poolState();
        int24 tick = f.tick;
        uint160 startSqrt = f.sqrtPrice;
        uint128 liquidity = f.liquidity;
        bool sell = endSqrt < startSqrt;
        while (true) {
            (int24 next, bool initialized) =
                logic.nextInitializedTickWithinOneWord(perp.poolId(), tick, sell, BitmapCache(0, 0));
            bool last = sell ? next <= endTick : next > endTick;
            uint160 sqrt = last ? endSqrt : TickMath.getSqrtPriceAtTick(next);
            (,, uint24 rate) = perp.modules().fees.fees(liquidity, PricePair(0, 0), PricePair(0, 0));
            fee += SqrtPriceMath.getAmount1Delta(startSqrt, sqrt, liquidity, !sell).fullMulDivUp(rate, E6);
            if (last) break;
            (tick, liquidity) = _crossTick(next, initialized, sell, liquidity);
            startSqrt = sqrt;
        }
    }

    function _crossTick(
        int24 next,
        bool initialized,
        bool sell,
        uint128 liquidity
    )
        private
        view
        returns (int24, uint128)
    {
        if (initialized) {
            (, int128 liquidityNet) = StateLibrary.getTickLiquidity(POOL_MANAGER, perp.poolId(), next);
            int256 liquidityDelta = sell ? -int256(liquidityNet) : int256(liquidityNet);
            liquidity = uint128(uint256(int256(uint256(liquidity)) + liquidityDelta));
        }
        return (sell ? next - 1 : next, liquidity);
    }

    function _abs(int256 value) private pure returns (uint256) {
        return uint256(value < 0 ? -value : value);
    }
}
