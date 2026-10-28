// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import { MakerFunding, PhysicalCapacity, PricePair, TickInfo } from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";

/// @dev Mock for `Perp` with getters for the market state that `Perp` keeps internal, and setters for states that
/// the entry points cannot reach directly. Tests upgrade a market to it with `Base.upgradeToPerpMock`, so these
/// functions read and write that market's own storage.
contract PerpMock is Perp {
    /*//////////////////////////////////////////////////////////////////////////
                                      GETTERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The AMM-price and index EMAs.
    function emas() external view returns (PricePair memory) {
        return _s.emas;
    }

    /// @dev The funding and LP-fee checkpoints a maker over [`lower`, `upper`] records at `currentTick`.
    function makerCheckpoints(
        int24 lower,
        int24 upper,
        int24 currentTick
    )
        external
        view
        returns (MakerFunding memory funding, uint256 lpFeeGrowthInsideX128)
    {
        funding = PerpLogic.makerCumlFunding(_s, lower, upper, currentTick, TickMath.getSqrtPriceAtTick(upper));
        lpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(_s, lower, upper, currentTick);
    }

    /// @dev The close-capacity ledger at X64 precision; `physicalCloseCapacity` floors it to whole perps.
    function rawPhysicalCapacity() external view returns (PhysicalCapacity memory) {
        return _s.physicalCap;
    }

    /// @dev The checkpoints stored for `tick`.
    function tickInfo(int24 tick) external view returns (TickInfo memory) {
        return _s.ticks[tick];
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      SETTERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Sets the margin of a position and moves `totalMargin` by the same amount.
    function setPositionMargin(uint256 posId, uint128 margin) external {
        _s.solvencyState.totalMargin = _s.solvencyState.totalMargin - _s.positions[posId].margin + margin;
        _s.positions[posId].margin = margin;
    }

    /// @dev Overwrites the close-capacity ledger, e.g. to model the rotation residue that swaps accumulate.
    function setRawPhysicalCapacity(PhysicalCapacity calldata physicalCap) external {
        _s.physicalCap = physicalCap;
    }
}
