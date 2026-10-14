// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IERC1822Proxiable} from "@openzeppelin/contracts/interfaces/draft-IERC1822.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {LibClone} from "solady/src/utils/LibClone.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {IAccountingToken} from "./interfaces/IAccountingToken.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {IPerpGuardHook} from "./interfaces/IPerpGuardHook.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {IWithdrawalController} from "./interfaces/IWithdrawalController.sol";
import {Q96, TICK_SPACING, POOL_MANAGER} from "./libraries/Constants.sol";
import {Errors} from "./libraries/Errors.sol";
import {SafeBeaconIndex} from "./libraries/SafeBeaconIndex.sol";
import {Modules, WithdrawalConfig} from "./libraries/Structs.sol";

/// @title PerpFactory
/// @notice See the documentation in {IPerpFactory}.
contract PerpFactory is IPerpFactory {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /// @notice The implementation cloned for both accounting currencies of each market.
    address public immutable ACCOUNTING_TOKEN_IMPL;
    /// @notice The shared hook that registers the Perp authorized to mutate each pool.
    address public immutable PERP_GUARD_HOOK;
    /// @notice The protocol-fee configuration and new-market implementation authority.
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    /// @notice The implementation cloned for each market's withdrawal controller.
    address public immutable WITHDRAWAL_CONTROLLER_IMPL;

    /// @inheritdoc IPerpFactory
    address public override perpImplementation;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sets the shared implementations, hook, and protocol-fee manager for new markets.
    /// @dev Token and controller implementations must have code; the Perp implementation must report the ERC-1967
    /// implementation slot.
    ///
    /// @param accountingTokenImpl The accounting-token clone implementation.
    /// @param protocolFeeManager The protocol-fee configuration and ownership authority.
    /// @param perpGuardHook The shared pool guard hook.
    /// @param withdrawalControllerImpl The withdrawal-controller clone implementation.
    /// @param perpImplementation_ The initial UUPS implementation for new markets.
    constructor(
        address accountingTokenImpl,
        IProtocolFeeManager protocolFeeManager,
        address perpGuardHook,
        address withdrawalControllerImpl,
        address perpImplementation_
    ) {
        // A codeless implementation would make clone initialization succeed silently (delegatecall to empty
        // code returns empty) while later calls revert decoding empty returndata.
        require(accountingTokenImpl.code.length != 0, NotAContract());
        require(withdrawalControllerImpl.code.length != 0, NotAContract());

        ACCOUNTING_TOKEN_IMPL = accountingTokenImpl;
        PERP_GUARD_HOOK = perpGuardHook;
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        WITHDRAWAL_CONTROLLER_IMPL = withdrawalControllerImpl;
        _setPerpImplementation(perpImplementation_);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   IMPLEMENTATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerpFactory
    function setPerpImplementation(address implementation) external override {
        require(msg.sender == PROTOCOL_FEE_MANAGER.owner(), NotProtocolOwner());
        _setPerpImplementation(implementation);
    }

    /// @dev Requires a deployed UUPS implementation. The code check comes first: proxiableUUID on a codeless
    /// address reverts while decoding, outside the try/catch.
    ///
    /// @param implementation The deployed UUPS implementation for new markets.
    function _setPerpImplementation(address implementation) internal {
        require(implementation.code.length != 0, NotAContract());
        try IERC1822Proxiable(implementation).proxiableUUID() returns (bytes32 slot) {
            require(slot == ERC1967Utils.IMPLEMENTATION_SLOT, InvalidPerpImplementation());
        } catch {
            revert InvalidPerpImplementation();
        }

        address previousImplementation = perpImplementation;
        perpImplementation = implementation;
        emit PerpImplementationSet(previousImplementation, implementation);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MARKET CREATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerpFactory
    function createPerp(
        address owner,
        address governor,
        Modules memory modules,
        uint24 emaWindow,
        uint32 latency,
        bytes32 salt,
        WithdrawalConfig memory withdrawalConfig
    ) external override returns (address perp) {
        require(emaWindow != 0, Errors.EmaWindowTooLow());

        uint128 indexX96 = SafeBeaconIndex.read(modules.beacon, latency);
        uint160 sqrtIndexX96 = uint256(indexX96).mulSqrt(Q96).toUint160();

        // Require the fee module's close-reserve interface before creating a market.
        modules.fees.maxSwapFee();

        bytes32 baseSalt = keccak256(abi.encode(msg.sender, salt));
        address currency0 = LibClone.cloneDeterministic(ACCOUNTING_TOKEN_IMPL, keccak256(abi.encode(baseSalt, 0)));
        address currency1 = LibClone.cloneDeterministic(ACCOUNTING_TOKEN_IMPL, keccak256(abi.encode(baseSalt, 1)));
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);
        address controller = LibClone.cloneDeterministic(WITHDRAWAL_CONTROLLER_IMPL, keccak256(abi.encode(baseSalt, 2)));

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(PERP_GUARD_HOOK)
        });
        PoolId poolId = poolKey.toId();

        uint256 protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();

        perp = address(
            new ERC1967Proxy(
                perpImplementation,
                abi.encodeCall(
                    IPerp.initialize,
                    (
                        PROTOCOL_FEE_MANAGER,
                        protocolFee,
                        owner,
                        governor,
                        controller,
                        modules,
                        poolKey,
                        emaWindow,
                        latency,
                        indexX96
                    )
                )
            )
        );
        // Perp initialization above calls the (creator-supplied) pricing module before this initialize runs.
        // A malicious module could front-initialize the controller clone, but the factory's own initialize then
        // reverts AlreadyInitialized, atomically reverting the whole creation - a self-DoS, never a hijack.
        IWithdrawalController(controller).initialize(perp, withdrawalConfig);

        int24 tick = POOL_MANAGER.initialize(poolKey, sqrtIndexX96);
        POOL_MANAGER.unlock(abi.encode(currency0, currency1, perp));
        IPerpGuardHook(PERP_GUARD_HOOK).registerPerp(poolKey, perp);

        emit PerpCreated(perp, poolId, modules, indexX96, emaWindow, latency, protocolFee, sqrtIndexX96, tick, owner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                             UNISWAP V4 UNLOCK CALLBACK
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Initializes both accounting tokens while the PoolManager is unlocked.
    /// @dev Reverts with `NotPoolManager` unless called by the configured PoolManager.
    /// @param data ABI-encoded accounting-token addresses and the market receiving their ERC-6909 claims.
    /// @return Empty callback data.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER), NotPoolManager());

        (address currency0, address currency1, address perp) = abi.decode(data, (address, address, address));

        IAccountingToken(currency0).initialize(perp);
        IAccountingToken(currency1).initialize(perp);

        return "";
    }
}
