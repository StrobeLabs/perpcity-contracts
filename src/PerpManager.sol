// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { IPerpManager } from "./interfaces/IPerpManager.sol";
import { BaseHook } from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { SwapParams, ModifyLiquidityParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { IMsgSender } from "@uniswap/v4-periphery/src/interfaces/IMsgSender.sol";
import { Perp } from "./libraries/Perp.sol";
import { LivePositionDetailsReverter } from "./libraries/LivePositionDetailsReverter.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MakerActions } from "./libraries/MakerActions.sol";
import { TakerActions } from "./libraries/TakerActions.sol";
import { Hook } from "./libraries/Hook.sol";

// manages state for all perps and contains hooks for uniswap pools
contract PerpManager is IPerpManager, BaseHook {
    using Perp for mapping(PoolId => Perp.State);
    using Perp for Perp.State;
    using MakerActions for Perp.State;
    using TakerActions for Perp.State;
    using Hook for Perp.State;
    using StateLibrary for IPoolManager;
    using SafeERC20 for IERC20;
    using LivePositionDetailsReverter for bytes;

    Contracts public externalContracts;
    uint256 public immutable CREATION_FEE; // Flat fee in usdc paid from perp creators to creationFeeRecipient (e.g. 5e6 = 5 usdc)

    mapping(PoolId => Perp.State) public perps;

    constructor(
        Contracts memory _externalContracts,
        uint256 _creationFee
    )
        BaseHook(_externalContracts.poolManager)
    {
        externalContracts = _externalContracts;
        CREATION_FEE = _creationFee;
    }

    // ------------
    // PERP ACTIONS
    // ------------

    function createPerp(CreatePerpParams memory params) external returns (PoolId perpId) {
        perpId = perps.createPerp(externalContracts, params);
        // transfer creation fee from sender to creation fee recipient
        externalContracts.usdc.safeTransferFrom(msg.sender, externalContracts.creationFeeRecipient, CREATION_FEE);
    }

    function openMakerPosition(
        PoolId perpId,
        OpenMakerPositionParams memory params
    )
        external
        returns (uint256 makerPosId)
    {
        return perps[perpId].openMakerPosition(externalContracts, params);
    }

    function addMakerMargin(PoolId perpId, AddMarginParams memory params) external {
        perps[perpId].addMakerMargin(externalContracts, params);
    }

    function closeMakerPosition(PoolId perpId, ClosePositionParams memory params) external {
        perps[perpId].closeMakerPosition(externalContracts, params, false);
    }

    function openTakerPosition(
        PoolId perpId,
        OpenTakerPositionParams memory params
    )
        external
        returns (uint256 takerPosId)
    {
        return perps[perpId].openTakerPosition(externalContracts, params);
    }

    function addTakerMargin(PoolId perpId, AddMarginParams memory params) external {
        perps[perpId].addTakerMargin(externalContracts, perpId, params);
    }

    function closeTakerPosition(PoolId perpId, ClosePositionParams memory params) external {
        perps[perpId].closeTakerPosition(externalContracts, params, false);
    }

    // function marketDeath(PoolId perpId) external {
    //     perps[perpId].marketDeath(externalContracts);
    // }

    // // -------------
    // /// TWAP ACTIONS
    // // -------------

    function increaseCardinalityNext(PoolId perpId, uint32 cardinalityNext) external {
        perps[perpId].increaseCardinalityNext(cardinalityNext);
    }

    // // ----
    // // VIEW / READ
    // // ----

    function getTWAP(PoolId perpId, uint32 twapSecondsAgo) external view returns (uint256) {
        (, int24 currentTick,,) = externalContracts.poolManager.getSlot0(perpId);
        return perps[perpId].getTWAP(twapSecondsAgo, currentTick);
    }

    function getMakerPosition(PoolId perpId, uint256 makerPosId) external view returns (IPerpManager.MakerState memory) {
        return perps[perpId].makerPositions[makerPosId];
    }

    function getTakerPosition(PoolId perpId, uint256 takerPosId) external view returns (IPerpManager.TakerState memory) {
        return perps[perpId].takerPositions[takerPosId];
    }

    // isn't view since it calls a non-view function that reverts with live position details
    function liveMakerDetails(
        PoolId perpId,
        uint256 makerPosId
    )
        external
        returns (int256 pnl, int256 fundingPayment, int256 effectiveMargin, bool isLiquidatable)
    {
        // params are minimized / maximized where possible to ensure no reverts
        ClosePositionParams memory params = ClosePositionParams({
            posId: makerPosId,
            minAmount1Out: 0,
            maxAmount1In: type(uint128).max,
            expiryWindow: type(uint32).max
        });

        // pass revert == true into close so we can parse live position details from the reason
        try perps[perpId].closeMakerPosition(externalContracts, params, true) { }
        catch (bytes memory reason) {
            (pnl, fundingPayment, effectiveMargin, isLiquidatable) = reason.parseLivePositionDetails();
        }
    }

    // isn't view since it calls a non-view function that reverts with live position details
    function liveTakerDetails(
        PoolId perpId,
        uint256 takerPosId
    )
        external
        returns (int256 pnl, int256 fundingPayment, int256 effectiveMargin, bool isLiquidatable)
    {
        // params are minimized / maximized where possible to ensure no reverts
        ClosePositionParams memory params = ClosePositionParams({
            posId: takerPosId,
            minAmount1Out: 0,
            maxAmount1In: type(uint128).max,
            expiryWindow: 60
        });

        // pass revert == true into close so we can parse live position details from the reason
        try perps[perpId].closeTakerPosition(externalContracts, params, true) { }
        catch (bytes memory reason) {
            (pnl, fundingPayment, effectiveMargin, isLiquidatable) = reason.parseLivePositionDetails();
        }
    }

    // function marketHealthX96(PoolId perpId) external view returns (uint256) {
    //     return perps[perpId].marketHealthX96(externalContracts);
    // }

    // // -----
    // // HOOKS
    // // -----

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: true,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: true,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata // hookData
    )
        internal
        override
        returns (bytes4)
    {
        return perps[key.toId()].beforeAddLiquidity(externalContracts, sender, key, params);
    }

    function _afterAddLiquidity(
        address, // sender
        PoolKey calldata key,
        ModifyLiquidityParams calldata, // params
        BalanceDelta, // delta
        BalanceDelta, // feesAccrued
        bytes calldata // hookData
    )
        internal
        override
        returns (bytes4, BalanceDelta)
    {
        return perps[key.toId()].afterAddLiquidity(externalContracts, key);
    }

    function _beforeRemoveLiquidity(
        address, // sender
        PoolKey calldata key,
        ModifyLiquidityParams calldata, // params
        bytes calldata // hookData
    )
        internal
        override
        returns (bytes4)
    {
        return perps[key.toId()].beforeRemoveLiquidity(externalContracts, key);
    }

    function _afterRemoveLiquidity(
        address, // sender
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta, // delta
        BalanceDelta, // feesAccrued
        bytes calldata // hookData
    )
        internal
        override
        returns (bytes4, BalanceDelta)
    {
        return perps[key.toId()].afterRemoveLiquidity(externalContracts, key, params);
    }

    // only set non-zero fee if the swap is for opening a position
    function _beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    )
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        return perps[key.toId()].beforeSwap(externalContracts, sender, key, params, hookData);
    }

    function _afterSwap(
        address, // sender
        PoolKey calldata key,
        SwapParams calldata, // params
        BalanceDelta, // delta
        bytes calldata // hookData
    )
        internal
        override
        returns (bytes4, int128)
    {
        return perps[key.toId()].afterSwap(externalContracts, key);
    }

    function _beforeDonate(
        address sender,
        PoolKey calldata, // key
        uint256, // amount0
        uint256, // amount1
        bytes calldata // hookData
    )
        internal
        view
        override
        returns (bytes4)
    {
        return Hook.beforeDonate(externalContracts, sender);
    }
}
