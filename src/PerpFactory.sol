// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "./interfaces/IPerp.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC1822Proxiable} from "@openzeppelin/contracts/interfaces/draft-IERC1822.sol";
import {Modules, WithdrawalConfig} from "./libraries/Structs.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {IWithdrawalController} from "./interfaces/IWithdrawalController.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IPerpGuardHook} from "./interfaces/IPerpGuardHook.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IAccountingToken} from "./interfaces/IAccountingToken.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {Q96, TICK_SPACING, POOL_MANAGER} from "./libraries/Constants.sol";
import {Errors} from "./libraries/Errors.sol";
import {SafeBeaconIndex} from "./libraries/SafeBeaconIndex.sol";

/// @dev OVERVIEW
/// This contract is the factory for perp markets. It creates new markets and records which markets were created by the
/// official Perp City factory. Markets are ERC-1967 proxies of the implementation the factory points to at creation;
/// the protocol owner can repoint it for later markets.
///
/// @dev CREATION FLOW
/// Creating a market deploys two accounting-token clones, sorts them as currency0 and currency1, deploys and
/// initializes the Perp proxy and its withdrawal controller, initializes the Uniswap V4 pool, initializes
/// accounting-token balances through the PoolManager unlock callback, registers the pool's Perp in the guard hook, and
/// marks the Perp as factory-created.

contract PerpFactory is IPerpFactory {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    address public immutable ACCOUNTING_TOKEN_IMPL;
    address public immutable PERP_GUARD_HOOK;
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    address public immutable WITHDRAWAL_CONTROLLER_IMPL;

    /// @inheritdoc IPerpFactory
    address public override perpImplementation;

    /// @notice True for markets created by this factory.
    /// @dev Historical provenance only: remains true after upgrades and does not certify the current implementation.
    mapping(address => bool) public perps;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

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

        perps[perp] = true;

        emit PerpCreated(perp, poolId, modules, indexX96, emaWindow, latency, protocolFee, sqrtIndexX96, tick, owner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                             UNISWAP V4 UNLOCK CALLBACK
    //////////////////////////////////////////////////////////////////////////*/

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER), NotPoolManager());

        (address currency0, address currency1, address perp) = abi.decode(data, (address, address, address));

        IAccountingToken(currency0).initialize(perp);
        IAccountingToken(currency1).initialize(perp);

        return "";
    }
}
