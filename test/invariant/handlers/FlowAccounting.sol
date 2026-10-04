// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Setup} from "../Setup.sol";
import {Perp} from "src/Perp.sol";
import {USDC, POOL_MANAGER, E6, Q96, MAX_PROTOCOL_FEE} from "src/libraries/Constants.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {PerpTickLogic} from "src/libraries/PerpTickLogic.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    FeeFund,
    Maker,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    Position,
    PositionPreview,
    PricePair,
    SolvencyState
} from "src/libraries/Structs.sol";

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

    function _wallets() internal view returns (uint256 sum) {
        for (uint256 i; i < 4; ++i) {
            sum += SafeTransferLib.balanceOf(USDC, actors.pick(i));
        }
        sum += SafeTransferLib.balanceOf(USDC, owner);
        sum += SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT);
    }

    function _beforeFlow(address target, bytes memory data) internal view returns (Flow memory f) {
        f.wallets = _wallets();
        if (target != address(perp)) return f;
        f.selector = bytes4(data);
        bytes memory args = new bytes(data.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = data[i + 4];
        }
        if (f.selector == Perp.openMaker.selector) {
            f.ingress = abi.decode(args, (OpenMakerParams)).margin;
        } else if (f.selector == Perp.openTaker.selector) {
            f.ingress = abi.decode(args, (OpenTakerParams)).margin;
        } else if (f.selector == Perp.adjustMaker.selector) {
            AdjustMakerParams memory p = abi.decode(args, (AdjustMakerParams));
            (f.posId, f.marginDelta, f.liquidityDelta) = (p.posId, p.marginDelta, p.liquidityDelta);
        } else if (f.selector == Perp.adjustTaker.selector) {
            AdjustTakerParams memory p = abi.decode(args, (AdjustTakerParams));
            (f.posId, f.marginDelta) = (p.posId, p.marginDelta);
        } else if (f.selector == Perp.liquidateMaker.selector || f.selector == Perp.liquidateTaker.selector) {
            (f.posId,, f.amount) = abi.decode(args, (uint256, address, uint128));
        } else if (f.selector == Perp.backstopMaker.selector || f.selector == Perp.backstopTaker.selector) {
            (f.posId, f.ingress,,) = abi.decode(args, (uint256, uint128, address, uint64));
        } else if (f.selector == Perp.donate.selector) {
            f.ingress = abi.decode(args, (uint128));
        }
        if (f.marginDelta > 0) f.ingress = uint128(f.marginDelta);
        if (f.posId != 0) {
            f.position = perp.positions(f.posId);
            f.maker = perp.makerDetails(f.posId);
            try perp.previewPosition(f.posId) returns (PositionPreview memory pv) {
                f.preview = pv;
            } catch {} // The corresponding write cannot succeed with an unreadable observation.
        }
        (f.tick, f.sqrtPrice,, f.liquidity) = perp.poolState();
        (f.cFeeRate, f.insFeeRate,) = perp.modules().fees.fees(f.liquidity, PricePair(0, 0), PricePair(0, 0));
        f.claim0 = POOL_MANAGER.balanceOf(address(perp), perp.CURRENCY_0().toId());
        f.claim1 = POOL_MANAGER.balanceOf(address(perp), perp.CURRENCY_1().toId());
        SolvencyState memory s = perp.solvencyState();
        FeeFund memory fees = perp.feeFund();
        (f.margin, f.debt, f.insurance) = (s.totalMargin, s.badDebt, fees.insurance);
        (f.creatorFees, f.protocolFees) = (fees.creatorFees, fees.protocolFees);
    }

    function _afterFlow(Flow memory f) internal {
        uint256 fundedWallets = _wallets() + f.ingress;
        if (fundedWallets < f.wallets) flowMismatch = true;
        else store.recordUsdcOut(fundedWallets - f.wallets);
        if (f.selector == bytes4(0)) return;

        int256 d0 = int256(POOL_MANAGER.balanceOf(address(perp), perp.CURRENCY_0().toId())) - int256(f.claim0);
        int256 d1 = int256(POOL_MANAGER.balanceOf(address(perp), perp.CURRENCY_1().toId())) - int256(f.claim1);
        bool swap = f.selector == Perp.openTaker.selector || f.selector == Perp.adjustTaker.selector
            || f.selector == Perp.liquidateTaker.selector;
        if (f.selector == Perp.donate.selector) {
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
        bool flipFeesSettled;
        if (swap && d0 != 0) {
            // Single-hop volume is |d1|. A flip (close then reopen) charges fees on each hop's quote, so
            // |closeQuote| + |openQuote| — net |d1| cancels when the hops oppose. Increases stay one hop.
            uint256 volume = _abs(d1);
            if (f.selector == Perp.adjustTaker.selector) {
                int256 oldPerp = int256(f.position.delta.amount0());
                int256 newPerp = oldPerp + d0;
                if (oldPerp != 0 && newPerp != 0 && (oldPerp < 0) != (newPerp < 0)) {
                    int256 openQuote = int256(perp.positions(f.posId).delta.amount1());
                    uint256 closeVolume = _abs(d1 - openQuote);
                    uint256 openVolume = _abs(openQuote);
                    // Close-hop fees, reserve realization, margin withdrawal, then open-hop fees.
                    // Those hops debit margin immediately; a single-hop swap defers its debit below.
                    swapFees = _predictSwapFees(f, closeVolume);
                    if (f.preview.pendingReserveUtil != 0) {
                        uint256 insuranceCredit = _insuranceIn(f, f.preview.pendingReserveUtil);
                        f.margin -= insuranceCredit;
                        f.preview.pendingReserveUtil = 0;
                    }
                    if (f.marginDelta < 0) {
                        _payout(f, uint256(-int256(f.marginDelta)));
                        f.marginDelta = 0;
                    }
                    swapFees += _predictSwapFees(f, openVolume);
                    swapFees += _lpFee(f);
                    flipFeesSettled = true;
                }
            }
            if (!flipFeesSettled) {
                uint256 protocol = volume.fullMulDivUp(perp.protocolFee(), E6);
                uint256 creator = volume.fullMulDivUp(f.cFeeRate, E6);
                uint256 insurance = volume.fullMulDivUp(f.insFeeRate, E6);
                swapFees = protocol + creator + insurance + _lpFee(f);
                uint256 liveFees = _haircut(f, protocol + creator);
                uint256 liveProtocol = protocol + creator == 0 ? 0 : liveFees.fullMulDiv(protocol, protocol + creator);
                f.protocolFees += liveProtocol;
                f.creatorFees += liveFees - liveProtocol;
                uint256 liveInsurance = _insuranceIn(f, insurance);
                store.addInsuranceIn(insurance);
                feeMarginDebit = liveFees + liveInsurance;
            }
        }

        uint256 reserveMarginDebit;
        bool realizesReserve = f.selector == Perp.adjustTaker.selector || f.selector == Perp.liquidateTaker.selector
            || f.selector == Perp.backstopTaker.selector;
        if (realizesReserve && f.preview.pendingReserveUtil != 0) {
            reserveMarginDebit = _insuranceIn(f, f.preview.pendingReserveUtil);
        }

        bool isLiq = f.selector == Perp.liquidateMaker.selector || f.selector == Perp.liquidateTaker.selector;
        if (isLiq) {
            _liquidationFlow(f, d0, d1, swapFees, feeMarginDebit, reserveMarginDebit);
        } else {
            f.margin -= feeMarginDebit;
            f.margin -= reserveMarginDebit;
            if (f.selector == Perp.adjustMaker.selector || f.selector == Perp.adjustTaker.selector) {
                if (f.marginDelta < 0) _payout(f, uint256(-int256(f.marginDelta)));
                bool removed = f.maker.liquidity == 0 || int256(uint256(f.maker.liquidity)) + f.liquidityDelta == 0;
                if (removed && int256(f.position.delta.amount0()) + d0 == 0) {
                    int256 equity =
                        f.preview.settledMargin + f.marginDelta - int256(swapFees) + f.position.delta.amount1() + d1;
                    if (equity < 0) flowMismatch = true;
                    else _payout(f, uint256(equity));
                }
            } else if (f.selector == Perp.collectCreatorFees.selector) {
                f.creatorFees = 0;
            } else if (f.selector == Perp.collectProtocolFees.selector) {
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
    ) private {
        int256 a0 = int256(f.position.delta.amount0()) + d0;
        int256 a1 = int256(f.position.delta.amount1()) + d1;
        uint256 remainingLiquidity = f.maker.liquidity == 0 ? 0 : f.maker.liquidity - f.amount;
        (uint256 value, int256 pnl) = PerpLogic.valPnl(
            toBalanceDelta(int128(a0), int128(a1)),
            f.sqrtPrice,
            TickMath.getSqrtPriceAtTick(f.maker.tickLower),
            TickMath.getSqrtPriceAtTick(f.maker.tickUpper),
            uint128(remainingLiquidity),
            f.preview.markPrice
        );
        uint256 feeBase = f.maker.liquidity == 0
            ? f.amount.fullMulDiv(f.preview.markPrice, Q96)
            : PerpLogic.makerMarkLiqFeeBase(
                f.position.delta,
                TickMath.getSqrtPriceAtTick(f.maker.tickLower),
                TickMath.getSqrtPriceAtTick(f.maker.tickUpper),
                f.maker.liquidity,
                uint128(f.amount),
                f.preview.markPrice
            );
        uint256 nominalFee = feeBase.fullMulDiv(perp.modules().fees.liqFee(), E6);
        int256 equity = f.preview.settledMargin - int256(swapFees) + pnl;
        uint256 fee;
        bool fullClose = remainingLiquidity == 0 && a0 == 0;
        if (f.maker.liquidity == 0) {
            // Production PriceImpact keys off the mark, so the zero spots match the band liquidateTaker reserved.
            Modules memory modules = perp.modules();
            uint256 reserve;
            if (a0 != 0) {
                (uint256 sqrtMin, uint256 sqrtMax) =
                    modules.priceImpact.sqrtPriceBounds(0, 0, 0, 0, f.preview.markPrice);
                reserve = PerpLiquidationLogic.takerCloseReserve(
                    int128(a0), value, sqrtMin, sqrtMax, modules.fees.maxSwapFee() + MAX_PROTOCOL_FEE
                );
            }
            fee = PerpLogic.capLiqFee(nominalFee, equity - int256(reserve));
        } else {
            fee = nominalFee.min(f.preview.payableLiqFee);
        }
        if (fullClose && equity < 0) {
            uint256 deficit = uint256(-equity);
            uint256 consumed = deficit.min(f.insurance);
            store.recordRealization(deficit, consumed);
            f.insurance -= consumed;
            f.margin += consumed;
            f.debt += deficit - consumed;
        }
        f.margin -= feeMarginDebit;
        f.margin -= reserveMarginDebit;
        if (fullClose && equity >= 0) _payout(f, uint256(equity) - fee);
        _payout(f, fee);
    }

    /// @dev Predicts protocol/creator/insurance fees and their debt/insurance side effects for one hop's quote volume.
    function _predictSwapFees(Flow memory f, uint256 volume) private returns (uint256) {
        uint256 protocol = volume.fullMulDivUp(perp.protocolFee(), E6);
        uint256 creator = volume.fullMulDivUp(f.cFeeRate, E6);
        uint256 insurance = volume.fullMulDivUp(f.insFeeRate, E6);
        uint256 liveFees = _haircut(f, protocol + creator);
        uint256 liveProtocol = protocol + creator == 0 ? 0 : liveFees.fullMulDiv(protocol, protocol + creator);
        f.protocolFees += liveProtocol;
        f.creatorFees += liveFees - liveProtocol;
        uint256 liveInsurance = _insuranceIn(f, insurance);
        store.addInsuranceIn(insurance);
        f.margin -= liveFees + liveInsurance;
        return protocol + creator + insurance;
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

    /// @dev Replay V4's quote segments, including empty bitmap-word boundaries, for the LP fee budget.
    /// Each segment quotes its own LP rate from the liquidity active before any tick-cross update.
    function _lpFee(Flow memory f) private view returns (uint256 fee) {
        (int24 endTick, uint160 endSqrt,,) = perp.poolState();
        int24 tick = f.tick;
        uint160 startSqrt = f.sqrtPrice;
        uint128 liquidity = f.liquidity;
        bool sell = endSqrt < startSqrt;
        while (true) {
            (int24 next, bool initialized) = PerpTickLogic.nextInitializedTickWithinOneWord(perp.POOL_ID(), tick, sell);
            bool last = sell ? next <= endTick : next > endTick;
            uint160 sqrt = last ? endSqrt : TickMath.getSqrtPriceAtTick(next);
            (,, uint24 rate) = perp.modules().fees.fees(liquidity, PricePair(0, 0), PricePair(0, 0));
            fee += SqrtPriceMath.getAmount1Delta(startSqrt, sqrt, liquidity, !sell).fullMulDivUp(rate, E6);
            if (last) break;
            if (initialized) {
                (, int128 net) = StateLibrary.getTickLiquidity(POOL_MANAGER, perp.POOL_ID(), next);
                liquidity = uint128(uint256(int256(uint256(liquidity)) + (sell ? -int256(net) : int256(net))));
            }
            startSqrt = sqrt;
            tick = sell ? next - 1 : next;
        }
    }

    function _abs(int256 value) private pure returns (uint256) {
        return uint256(value < 0 ? -value : value);
    }
}
