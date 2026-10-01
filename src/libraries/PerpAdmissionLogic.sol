// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {AdmissionLeg, Position} from "./Structs.sol";
import {Q96} from "./Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";

/// @dev Taker admission-leg bookkeeping. Legs split inventory so a favourable fill cannot cancel a
/// prior loss for initial-margin admission; real equity still uses the full position delta.
/// Mutators return the updated Position because external library calls do not write memory back.
library PerpAdmissionLogic {
    using FixedPointMathLib for *;
    using SafeCastLib for *;
    using SignedFixedPointMathLib for *;

    /// @dev Cash-backed admission PnL. Sum the negative leg PnLs, then add a negative admission gap
    /// (`delta.amount1` minus the legs' `amount1`) in full. Return the more negative of that sum and
    /// min(0, valPnl(delta)): a split-rounding wei cannot admit easier than the real loss, and the gap is
    /// not subtracted a second time when the real loss is already tighter.
    function admissionPnl(Position memory pos, uint256 markPrice) external pure returns (int256) {
        AdmissionLeg memory l0 = pos.leg0;
        AdmissionLeg memory l1 = pos.leg1;
        if (l0.amount0 == 0 && l1.amount0 == 0) {
            l0 = AdmissionLeg({amount0: pos.delta.amount0(), amount1: pos.delta.amount1()});
        }

        int256 bucket;
        if (l0.amount0 != 0) {
            int256 p0 = _legPnl(l0, markPrice);
            if (p0 < 0) bucket += p0;
        }
        if (l1.amount0 != 0) {
            int256 p1 = _legPnl(l1, markPrice);
            if (p1 < 0) bucket += p1;
        }

        // Locked-in quote the legs do not hold. A positive gap is favourable quote excluded from admission.
        int256 gap = int256(pos.delta.amount1()) - int256(l0.amount1) - int256(l1.amount1);
        if (gap < 0) bucket += gap;

        int256 combined = _deltaPnl(pos.delta.amount0(), pos.delta.amount1(), markPrice);
        if (combined > 0) combined = 0;
        return bucket < combined ? bucket : combined;
    }

    /// @dev Replace legs with a single fragment equal to the current delta (gap 0).
    function setSingleLeg(Position memory pos) external pure returns (Position memory) {
        pos.leg0 = AdmissionLeg({amount0: pos.delta.amount0(), amount1: pos.delta.amount1()});
        pos.leg1 = AdmissionLeg({amount0: 0, amount1: 0});
        return pos;
    }

    function clearLegs(Position memory pos) external pure returns (Position memory) {
        pos.leg0 = AdmissionLeg({amount0: 0, amount1: 0});
        pos.leg1 = AdmissionLeg({amount0: 0, amount1: 0});
        return pos;
    }

    /// @dev Same-side increase: group existing legs and the new fill by pnl at mark into at most one
    /// loss leg (pnl < 0) and one gain leg (pnl >= 0). Gap is unchanged.
    function mergeIncrease(Position memory pos, AdmissionLeg memory fill, uint256 markPrice)
        external
        pure
        returns (Position memory)
    {
        pos = _ensureLegs(pos);

        AdmissionLeg memory loss;
        AdmissionLeg memory gain;
        bool hasLoss;
        bool hasGain;

        (hasLoss, loss, hasGain, gain) = _accumulateGroup(pos.leg0, hasLoss, loss, hasGain, gain, markPrice);
        (hasLoss, loss, hasGain, gain) = _accumulateGroup(pos.leg1, hasLoss, loss, hasGain, gain, markPrice);
        (hasLoss, loss, hasGain, gain) = _accumulateGroup(fill, hasLoss, loss, hasGain, gain, markPrice);

        if (hasLoss) {
            pos.leg0 = loss;
            pos.leg1 = hasGain ? gain : AdmissionLeg({amount0: 0, amount1: 0});
        } else {
            pos.leg0 = hasGain ? gain : AdmissionLeg({amount0: 0, amount1: 0});
            pos.leg1 = AdmissionLeg({amount0: 0, amount1: 0});
        }
        return pos;
    }

    /// @dev Partial reduce / partial liquidation: scale legs toward zero, keep amount0 sum = targetPerp,
    /// then add a positive residual quote only to a leg whose PnL is already non-negative. A negative
    /// residual stays off both legs so the admission gap stays negative. `pos.delta` must already be the
    /// post-action delta.
    function scaleTowardTarget(Position memory pos, int128 oldPerp, int128 targetPerp, uint256 markPrice)
        external
        pure
        returns (Position memory)
    {
        if (targetPerp == 0) {
            pos.leg0 = AdmissionLeg({amount0: 0, amount1: 0});
            pos.leg1 = AdmissionLeg({amount0: 0, amount1: 0});
            return pos;
        }
        pos = _ensureLegs(pos);
        pos = _mergeEqualPnl(pos, markPrice);

        uint256 oldAbs = oldPerp.abs();
        uint256 targetAbs = targetPerp.abs();

        AdmissionLeg memory pre0 = pos.leg0;
        AdmissionLeg memory pre1 = pos.leg1;

        AdmissionLeg memory l0 = pos.leg0;
        AdmissionLeg memory l1 = pos.leg1;
        if (l0.amount0 != 0) {
            l0.amount0 = _scaleTowardZero(l0.amount0, targetAbs, oldAbs);
            l0.amount1 = _scaleTowardZero(l0.amount1, targetAbs, oldAbs);
        }
        if (l1.amount0 != 0) {
            l1.amount0 = _scaleTowardZero(l1.amount0, targetAbs, oldAbs);
            l1.amount1 = _scaleTowardZero(l1.amount1, targetAbs, oldAbs);
        }

        if (l0.amount0 == 0) l0.amount1 = 0;
        if (l1.amount0 == 0) l1.amount1 = 0;

        int256 leftover = int256(targetPerp) - int256(l0.amount0) - int256(l1.amount0);
        if (leftover != 0) {
            bool prefer0 = _preferLowerPnl(pre0, pre1, markPrice);
            if (l0.amount0 == 0 && l1.amount0 == 0) {
                if (prefer0) l0.amount0 = leftover.toInt128();
                else l1.amount0 = leftover.toInt128();
            } else if (l1.amount0 == 0 || (l0.amount0 != 0 && prefer0)) {
                l0.amount0 = (int256(l0.amount0) + leftover).toInt128();
            } else {
                l1.amount0 = (int256(l1.amount0) + leftover).toInt128();
            }
        }

        if (l0.amount0 == 0 && l1.amount0 != 0) {
            l0 = l1;
            l1 = AdmissionLeg({amount0: 0, amount1: 0});
        }

        int256 residualQuote = int256(pos.delta.amount1()) - int256(l0.amount1) - int256(l1.amount1);
        // A negative residual is locked-in loss. Leave it in the gap; admissionPnl subtracts it once.
        if (residualQuote > 0) {
            int256 p0 = l0.amount0 == 0 ? int256(0) : _legPnl(l0, markPrice);
            int256 p1 = l1.amount0 == 0 ? int256(0) : _legPnl(l1, markPrice);

            if (l0.amount0 != 0 && p0 >= 0 && (l1.amount0 == 0 || p1 < 0 || p0 >= p1)) {
                l0.amount1 = (int256(l0.amount1) + residualQuote).toInt128();
            } else if (l1.amount0 != 0 && p1 >= 0) {
                l1.amount1 = (int256(l1.amount1) + residualQuote).toInt128();
            }
        }

        pos.leg0 = l0;
        pos.leg1 = l1.amount0 == 0 ? AdmissionLeg({amount0: 0, amount1: 0}) : l1;
        return pos;
    }

    function _ensureLegs(Position memory pos) private pure returns (Position memory) {
        if (pos.leg0.amount0 == 0 && pos.leg1.amount0 == 0 && pos.delta.amount0() != 0) {
            pos.leg0 = AdmissionLeg({amount0: pos.delta.amount0(), amount1: pos.delta.amount1()});
        }
        return pos;
    }

    function _mergeEqualPnl(Position memory pos, uint256 markPrice) private pure returns (Position memory) {
        if (pos.leg0.amount0 == 0 || pos.leg1.amount0 == 0) return pos;
        if (_legPnl(pos.leg0, markPrice) != _legPnl(pos.leg1, markPrice)) return pos;
        pos.leg0.amount0 = (int256(pos.leg0.amount0) + int256(pos.leg1.amount0)).toInt128();
        pos.leg0.amount1 = (int256(pos.leg0.amount1) + int256(pos.leg1.amount1)).toInt128();
        pos.leg1 = AdmissionLeg({amount0: 0, amount1: 0});
        return pos;
    }

    function _accumulateGroup(
        AdmissionLeg memory leg,
        bool hasLoss,
        AdmissionLeg memory loss,
        bool hasGain,
        AdmissionLeg memory gain,
        uint256 markPrice
    ) private pure returns (bool, AdmissionLeg memory, bool, AdmissionLeg memory) {
        if (leg.amount0 == 0) return (hasLoss, loss, hasGain, gain);
        if (_legPnl(leg, markPrice) < 0) {
            if (hasLoss) {
                loss.amount0 = (int256(loss.amount0) + int256(leg.amount0)).toInt128();
                loss.amount1 = (int256(loss.amount1) + int256(leg.amount1)).toInt128();
            } else {
                loss = leg;
                hasLoss = true;
            }
        } else if (hasGain) {
            gain.amount0 = (int256(gain.amount0) + int256(leg.amount0)).toInt128();
            gain.amount1 = (int256(gain.amount1) + int256(leg.amount1)).toInt128();
        } else {
            gain = leg;
            hasGain = true;
        }
        return (hasLoss, loss, hasGain, gain);
    }

    function _preferLowerPnl(AdmissionLeg memory a, AdmissionLeg memory b, uint256 markPrice)
        private
        pure
        returns (bool preferA)
    {
        if (b.amount0 == 0) return true;
        if (a.amount0 == 0) return false;
        return _legPnl(a, markPrice) <= _legPnl(b, markPrice);
    }

    function _scaleTowardZero(int128 x, uint256 num, uint256 den) private pure returns (int128) {
        if (x == 0 || num == 0) return 0;
        if (x > 0) return uint256(uint128(x)).fullMulDiv(num, den).toInt256().toInt128();
        return -uint256(uint128(-x)).fullMulDiv(num, den).toInt256().toInt128();
    }

    function _legPnl(AdmissionLeg memory leg, uint256 markPrice) private pure returns (int256) {
        return _deltaPnl(leg.amount0, leg.amount1, markPrice);
    }

    /// @dev Same rounding as PerpLogic.valPnl(Delta, mark): perpVal + amount1.
    function _deltaPnl(int128 amount0, int128 amount1, uint256 markPrice) private pure returns (int256) {
        return amount0.sFullMulDiv(markPrice.toInt256(), Q96, false) + amount1;
    }
}
