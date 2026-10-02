// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "./Perp.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC1822Proxiable} from "@openzeppelin/contracts/interfaces/draft-IERC1822.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "./libraries/Structs.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IPerpGuardHook} from "./interfaces/IPerpGuardHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IAccountingToken} from "./interfaces/IAccountingToken.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {Q96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96, TICK_SPACING, POOL_MANAGER} from "./libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

/// @dev OVERVIEW
/// This contract is the factory for perp markets. It creates new markets and records which markets were created by the
/// official Perp City factory. Each market is an initialized UUPS proxy with its own upgrade authority.
///
/// @dev CREATION FLOW
/// Creating a market deploys two accounting-token clones, sorts them as currency0 and currency1, deploys and initializes the Perp proxy,
/// initializes the Uniswap V4 pool, initializes accounting-token balances through the PoolManager unlock callback,
/// registers the pool's Perp in the guard hook, and marks the Perp as factory-created.

contract PerpFactory is IPerpFactory {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    address public immutable ACCOUNTING_TOKEN_IMPL;
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    address public immutable PERP_GUARD_HOOK;

    /// @notice The current UUPS implementation used for new markets. Existing markets upgrade independently.
    address public PERP_IMPLEMENTATION;

    mapping(address => bool) public perps;

    constructor(
        address accountingTokenImpl,
        IProtocolFeeManager protocolFeeManager,
        address perpGuardHook,
        address perpImplementation
    ) {
        _setPerpImplementation(perpImplementation);
        ACCOUNTING_TOKEN_IMPL = accountingTokenImpl;
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        PERP_GUARD_HOOK = perpGuardHook;
    }

    /// @inheritdoc IPerpFactory
    function setPerpImplementation(address implementation) external {
        require(msg.sender == Ownable(address(PROTOCOL_FEE_MANAGER)).owner(), NotProtocolOwner());
        _setPerpImplementation(implementation);
    }

    function _setPerpImplementation(address implementation) internal {
        require(implementation.code.length != 0, InvalidPerpImplementation());
        try IERC1822Proxiable(implementation).proxiableUUID() returns (bytes32 slot) {
            require(slot == ERC1967Utils.IMPLEMENTATION_SLOT, InvalidPerpImplementation());
        } catch {
            revert InvalidPerpImplementation();
        }
        address previousImplementation = PERP_IMPLEMENTATION;
        PERP_IMPLEMENTATION = implementation;
        emit PerpImplementationSet(previousImplementation, implementation);
    }

    /// @inheritdoc IPerpFactory
    function createPerp(
        address owner,
        string memory name,
        string memory symbol,
        string memory tokenUri,
        Modules memory modules,
        uint24 emaWindow,
        bytes32 salt
    ) external returns (address perp) {
        require(emaWindow != 0, EmaWindowTooLow());

        uint256 indexX96 = modules.beacon.index();
        uint160 sqrtIndexX96 = indexX96.mulSqrt(Q96).toUint160();
        require(sqrtIndexX96 >= MIN_SQRT_PRICE_X96, StartingPriceTooLow());
        require(sqrtIndexX96 <= MAX_SQRT_PRICE_X96, StartingPriceTooHigh());

        bytes32 baseSalt = keccak256(abi.encode(msg.sender, salt));
        address currency0 = LibClone.cloneDeterministic(ACCOUNTING_TOKEN_IMPL, keccak256(abi.encode(baseSalt, 0)));
        address currency1 = LibClone.cloneDeterministic(ACCOUNTING_TOKEN_IMPL, keccak256(abi.encode(baseSalt, 1)));
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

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
                PERP_IMPLEMENTATION,
                abi.encodeCall(
                    Perp.initialize,
                    (
                        PROTOCOL_FEE_MANAGER,
                        protocolFee,
                        owner,
                        name,
                        symbol,
                        tokenUri,
                        modules,
                        poolKey,
                        emaWindow,
                        indexX96.toUint128()
                    )
                )
            )
        );

        int24 tick = POOL_MANAGER.initialize(poolKey, sqrtIndexX96);
        POOL_MANAGER.unlock(abi.encode(currency0, currency1, perp));
        IPerpGuardHook(PERP_GUARD_HOOK).registerPerp(poolKey, perp);

        perps[perp] = true;

        emit PerpCreated(
            perp, poolId, modules, indexX96, emaWindow, protocolFee, sqrtIndexX96, tick, owner, name, symbol, tokenUri
        );
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER), NotPoolManager());

        (address currency0, address currency1, address perp) = abi.decode(data, (address, address, address));

        IAccountingToken(currency0).initialize(perp);
        IAccountingToken(currency1).initialize(perp);

        return "";
    }
}
