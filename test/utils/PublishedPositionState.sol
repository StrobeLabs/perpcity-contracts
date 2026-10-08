// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Maker, MakerFunding, Position, SwapResult} from "src/libraries/Structs.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev Replays lifecycle logs over a pre-call snapshot and compares published fields with storage.
library PublishedPositionState {
    struct State {
        Position position;
        Maker maker;
        address owner;
        uint128 totalMargin;
    }

    function snapshot(IPerp perp, uint256 posId) internal view returns (State memory state) {
        state.position = perp.positions(posId);
        state.maker = perp.makerDetails(posId);
        state.owner = Perp(address(perp)).positionOwner(posId);
        state.totalMargin = perp.solvencyState().totalMargin;
    }

    function check(IPerp perp, uint256 posId, State memory beforeState, Vm.Log[] memory logs) internal view {
        State memory published = abi.decode(abi.encode(beforeState), (State));
        int128 lastMarginDelta;
        // Fixed arrays skip unused ABI words in each event prefix.
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if (log.emitter != address(perp)) continue;
            bytes32 sig = log.topics[0];
            if (sig == IPerp.MarginTransferred.selector) {
                (lastMarginDelta, published.totalMargin) = abi.decode(log.data, (int128, uint128));
            } else if (
                sig == IPerp.SwapFeesRemovedFromMargin.selector
                    || sig == IPerp.UtilizationReserveRemovedFromMargin.selector
            ) {
                (, published.totalMargin) = abi.decode(log.data, (uint256, uint128));
            }
            if (log.topics.length < 2 || uint256(log.topics[1]) != posId) continue;
            if (sig == IPerp.PositionOwnerUpdated.selector) {
                published.owner = address(uint160(uint256(log.topics[3])));
            } else if (sig == IPerp.MakerOpened.selector) {
                (
                    int24 lower,
                    int24 upper,
                    uint128 liquidity,
                    BalanceDelta delta,
                    int256 base,
                    MakerFunding memory funding
                ) = abi.decode(log.data, (int24, int24, uint128, BalanceDelta, int256, MakerFunding));
                published.maker.tickLower = lower;
                published.maker.tickUpper = upper;
                // The posted margin is the opening call's MarginTransferred deposit, emitted just before.
                _applyPosition(published, uint128(lastMarginDelta), delta, base);
                _applyMaker(published.maker, liquidity, funding);
            } else if (
                sig == IPerp.MakerAdjusted.selector || sig == IPerp.MakerConverted.selector
                    || sig == IPerp.MakerClosed.selector
            ) {
                (, BalanceDelta delta, uint128 margin, uint128 liquidity, int256 base, MakerFunding memory funding) =
                    abi.decode(log.data, (bytes32[4], BalanceDelta, uint128, uint128, int256, MakerFunding));
                _applyPosition(published, margin, delta, base);
                _applyMaker(published.maker, liquidity, funding);
                if (sig != IPerp.MakerAdjusted.selector) {
                    published.maker.tickLower = 0;
                    published.maker.tickUpper = 0;
                }
                if (sig == IPerp.MakerClosed.selector) published.position.delta = BalanceDelta.wrap(0);
            } else if (sig == IPerp.MakerBackstopped.selector) {
                (, uint128 margin, BalanceDelta delta, uint128 liquidity, int256 base, MakerFunding memory funding) =
                    abi.decode(log.data, (bytes32[4], uint128, BalanceDelta, uint128, int256, MakerFunding));
                _applyPosition(published, margin, delta, base);
                _applyMaker(published.maker, liquidity, funding);
            } else if (sig == IPerp.TakerOpened.selector) {
                (uint128 margin, SwapResult memory receipt, int256 base) =
                    abi.decode(log.data, (uint128, SwapResult, int256));
                // The event carries the posted margin; the position stores it net of the swap fees.
                uint128 netMargin = uint128(uint256(int256(uint256(margin)) - receipt.totalFeeAmt));
                _applyPosition(published, netMargin, receipt.delta, base);
            } else if (sig == IPerp.TakerAdjusted.selector || sig == IPerp.TakerClosed.selector) {
                (, BalanceDelta delta, uint128 margin, int256 base) =
                    abi.decode(log.data, (bytes32[11], BalanceDelta, uint128, int256));
                _applyPosition(published, margin, delta, base);
                if (sig == IPerp.TakerClosed.selector) published.position.delta = BalanceDelta.wrap(0);
            } else if (sig == IPerp.TakerBackstopped.selector) {
                (, BalanceDelta delta, uint128 margin, int256 base) =
                    abi.decode(log.data, (bytes32[4], BalanceDelta, uint128, int256));
                _applyPosition(published, margin, delta, base);
            }
        }
        State memory actual = snapshot(perp, posId);
        require(published.position.margin == actual.position.margin, "published position margin differs");
        require(
            published.position.lastCumlFundingX96 == actual.position.lastCumlFundingX96,
            "published base funding checkpoint differs"
        );
        require(
            BalanceDelta.unwrap(published.position.delta) == BalanceDelta.unwrap(actual.position.delta),
            "published inventory differs"
        );
        require(published.maker.liquidity == actual.maker.liquidity, "published liquidity differs");
        require(
            published.maker.tickLower == actual.maker.tickLower && published.maker.tickUpper == actual.maker.tickUpper,
            "published band differs"
        );
        require(
            keccak256(abi.encode(published.maker.lastCumlFunding))
                == keccak256(abi.encode(actual.maker.lastCumlFunding)),
            "published maker funding checkpoint differs"
        );
        require(published.owner == actual.owner, "published owner differs");
        require(published.totalMargin == actual.totalMargin, "last totalMargin differs");
    }

    function _applyPosition(State memory state, uint128 margin, BalanceDelta delta, int256 base) private pure {
        state.position = Position(delta, margin, base);
    }

    function _applyMaker(Maker memory maker, uint128 liquidity, MakerFunding memory funding) private pure {
        maker.liquidity = liquidity;
        maker.lastCumlFunding = funding;
    }
}
