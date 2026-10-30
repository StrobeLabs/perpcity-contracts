// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IUnlockCallback } from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";

import { IPerp } from "src/interfaces/IPerp.sol";
import {
    BitmapCache,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    OpenInterest,
    PhysicalCapacity,
    Position,
    PricePair,
    SolvencyState,
    SwapResult,
    Taker,
    TickInfo
} from "src/libraries/Structs.sol";

/// @dev The functions `PerpMock` adds to `Perp`: getters and setters for state the entry points keep internal, and
/// mirrors of the library functions tests call directly. `PerpMock` compiles via IR, so tests compiled without it call
/// these through `IPerpMock`.
interface IPerpMockExtension {
    /*//////////////////////////////////////////////////////////////////////////
                                      GETTERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The AMM-price and index EMAs.
    function emas() external view returns (PricePair memory);

    /// @dev The funding and LP-fee checkpoints a maker over [`lower`, `upper`] records at `currentTick`.
    function makerCheckpoints(
        int24 lower,
        int24 upper,
        int24 currentTick
    )
        external
        view
        returns (MakerFunding memory funding, uint256 lpFeeGrowthInsideX128);

    /// @dev The close-capacity ledger at X64 precision; `physicalCloseCapacity` floors it to whole perps.
    function rawPhysicalCapacity() external view returns (PhysicalCapacity memory);

    /// @dev The checkpoints stored for `tick`.
    function tickInfo(int24 tick) external view returns (TickInfo memory);

    /*//////////////////////////////////////////////////////////////////////////
                                      SETTERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Overwrites the stored cumulatives.
    function setCumulatives(Cumulatives calldata cumls) external;

    /// @dev Overwrites the fee fund.
    function setFeeFund(FeeFund calldata feeFund) external;

    /// @dev Overwrites the funding state.
    function setFundingState(FundingState calldata fundingState) external;

    /// @dev Overwrites the stored maker details of `posId`.
    function setMaker(uint256 posId, Maker calldata maker) external;

    /// @dev Overwrites the open interest.
    function setOpenInterest(OpenInterest calldata oi) external;

    /// @dev Sets the margin of a position and moves `totalMargin` by the same amount.
    function setPositionMargin(uint256 posId, uint128 margin) external;

    /// @dev Overwrites the stored protocol fee, which `syncProtocolFee` otherwise copies from the fee manager.
    function setProtocolFee(uint256 protocolFee) external;

    /// @dev Overwrites the donation permission without the owner check of `setPermissionlessDonationsEnabled`.
    function setRawPermissionlessDonationsEnabled(bool enabled) external;

    /// @dev Overwrites the close-capacity ledger, e.g. to model the rotation residue that swaps accumulate.
    function setRawPhysicalCapacity(PhysicalCapacity calldata physicalCap) external;

    /// @dev Overwrites the TVL cap without the governor check of `setTvlCap`.
    function setRawTvlCap(uint256 tvlCap) external;

    /// @dev Overwrites the solvency state.
    function setSolvencyState(SolvencyState calldata solvencyState) external;

    /// @dev Overwrites the stored taker checkpoints of `posId`.
    function setTaker(uint256 posId, Taker calldata taker) external;

    /// @dev Overwrites the checkpoints stored for `tick`.
    function setTickInfo(int24 tick, TickInfo calldata info) external;

    /*//////////////////////////////////////////////////////////////////////////
                                  LIBRARY MIRRORS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev `PerpLiquidationLogic.accountBadDebt` over this contract's storage.
    function accountBadDebt(int256 equity) external returns (uint256 remainingEquity);

    /// @dev `PerpAmmLogic.accrueSwapFees` over this contract's storage.
    function accrueSwapFees(
        uint256 volume,
        uint256 creatorFeeNumerator,
        uint256 insuranceFeeNumerator
    )
        external
        returns (uint256 protocolFeeAmt, uint256 creatorFeeAmt, uint256 insuranceFeeAmt, uint256 feeFundFeeAmt);

    /// @dev `PerpLogic.calcCapacityX64`.
    function calcCapacityX64(
        uint160 sqrtAmmPrice,
        uint160 sqrtPriceLower,
        uint160 sqrtPriceUpper,
        uint128 liquidity
    )
        external
        pure
        returns (uint256 longX64, uint256 shortX64);

    /// @dev `PerpLogic.capLiqFee`.
    function capLiqFee(uint256 nominalReward, int256 equityBeforeReward) external pure returns (uint256 paid);

    /// @dev `PerpLogic.checkActionHealth`.
    function checkActionHealth(
        uint24 initMr,
        bool repairEligible,
        int256 preEquity,
        uint256 preVal,
        int256 postMargin,
        int256 postPnl,
        uint256 postVal
    )
        external
        pure;

    /// @dev `PerpLogic.currentTaker` over this contract's storage.
    function currentTaker(int128 perpDelta) external view returns (Taker memory);

    /// @dev `PerpLiquidationLogic.healthImproved`.
    function healthImproved(
        int256 equityBefore,
        uint256 valBefore,
        int256 equityAfter,
        uint256 valAfter
    )
        external
        pure
        returns (bool);

    /// @dev `PerpLogic.isHealthy`.
    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) external pure returns (bool);

    /// @dev `PerpLogic.lockedInLoss`.
    function lockedInLoss(
        BalanceDelta oldDelta,
        BalanceDelta netDelta,
        int256 margin
    )
        external
        pure
        returns (int256 loss);

    /// @dev `PerpLogic.makerCumlFunding` over this contract's ticks at the given cumulatives.
    function makerCumlFunding(
        Cumulatives calldata cumls,
        int24 lowerTick,
        int24 upperTick,
        int24 currentTick,
        uint160 sqrtPriceU
    )
        external
        view
        returns (MakerFunding memory makerFunding);

    /// @dev `PerpLogic.makerFundingAccrued` at the given cumulatives.
    function makerFundingAccrued(
        Cumulatives calldata cumls,
        Position calldata pos,
        Maker calldata maker,
        MakerFunding calldata makerFunding,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU
    )
        external
        pure
        returns (int256 funding);

    /// @dev `PerpLogic.makerMarkLiqFeeBase`.
    function makerMarkLiqFeeBase(
        BalanceDelta delta,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU,
        uint128 liquidity,
        uint128 liquidityAmount,
        uint256 markP
    )
        external
        pure
        returns (uint256 feeBase);

    /// @dev `PerpAmmLogic.nextInitializedTickWithinOneWord`.
    function nextInitializedTickWithinOneWord(
        PoolId poolId,
        int24 tick,
        bool lte,
        BitmapCache calldata bitmap
    )
        external
        view
        returns (int24 next, bool initialized);

    /// @dev `PerpLogic.realizeReserve` over this contract's storage, for the taker checkpoints stored for `posId`.
    function realizeReserve(uint256 posId, int128 perpDelta) external returns (uint256 insuranceCredit);

    /// @dev `PerpLogic.removeReserveFromMargin` over this contract's storage.
    function removeReserveFromMargin(uint256 insuranceCredit) external;

    /// @dev `PerpLogic.removeSwapFeesFromMargin` over this contract's storage.
    function removeSwapFeesFromMargin(SwapResult calldata sr) external;

    /// @dev `PerpUtilizationLogic.reserveAccrued`.
    function reserveAccrued(
        Cumulatives calldata cumls,
        Taker calldata taker,
        int128 perpDelta
    )
        external
        pure
        returns (uint256);

    /// @dev `PerpAmmLogic.rotatePhysicalCapacity` over this contract's storage.
    function rotatePhysicalCapacity(int256 perpDelta, int256 filledPerpDelta) external;

    /// @dev `PerpAmmLogic.socializeLoss` over this contract's solvency state.
    function socializeLoss(uint256 originalAmt) external returns (uint256 remainingAmt);

    /// @dev `PerpUtilizationLogic.split`.
    function split(
        uint256 feePerPerpX96,
        uint128 oi,
        uint128 capacity
    )
        external
        pure
        returns (uint256 makerReward, uint256 reservePerPerpX96);

    /// @dev `PerpLiquidationLogic.takerCloseReserve`.
    function takerCloseReserve(
        int128 amount0,
        uint256 valAtMark,
        uint256 sqrtMin,
        uint256 sqrtMax,
        uint256 maxSwapFeeE6
    )
        external
        pure
        returns (uint256);

    /// @dev `PerpLogic.takerFeesAccrued` at the given cumulatives.
    function takerFeesAccrued(
        Cumulatives calldata cumls,
        Taker calldata taker,
        Position calldata pos
    )
        external
        pure
        returns (int256 total, int256 funding, uint256 util);

    /// @dev `PerpLogic.takerFeesAccrued` at this contract's stored cumulatives.
    function takerFeesAccrued(
        Taker calldata taker,
        Position calldata pos
    )
        external
        view
        returns (int256 total, int256 funding, uint256 util);

    /// @dev `PerpLogic.transferMargin` over this contract's storage.
    function transferMargin(int128 marginDelta, address to) external;

    /// @dev `PerpLogic.updatePhysicalCapacity` over this contract's storage.
    function updatePhysicalCapacity(uint256 longX64, uint256 shortX64, bool add) external;

    /// @dev `PerpLogic.valPnl` for a maker range.
    function valPnl(
        BalanceDelta delta,
        uint160 sqrtAmmP,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU,
        uint128 liq,
        uint256 markP
    )
        external
        pure
        returns (uint256 posVal, int256 unrealizedPnl);

    /// @dev `PerpLogic.valPnl` at the mark price.
    function valPnl(BalanceDelta delta, uint256 markP) external pure returns (uint256 posVal, int256 unrealizedPnl);
}

/// @dev The full surface of a market whose implementation is `PerpMock`: `IPerp`, the pool callback, the mock's
/// extension, and the ownership transfer and UUPS upgrade entry points. `PerpMock` cannot inherit this interface
/// because `Perp.owner` overrides two bases without being virtual.
interface IPerpMock is IPerp, IUnlockCallback, IPerpMockExtension {
    /// @dev `Ownable.transferOwnership`, which `Perp` inherits but `IPerp` does not declare.
    function transferOwnership(address newOwner) external payable;

    /// @dev `UUPSUpgradeable.upgradeToAndCall`, which `Perp` inherits but `IPerp` does not declare.
    function upgradeToAndCall(address newImplementation, bytes calldata data) external payable;
}
