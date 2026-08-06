// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "./Perp.sol";
import "./libraries/Structs.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {IWithdrawalController} from "./interfaces/IWithdrawalController.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IPerpGuardHook} from "./interfaces/IPerpGuardHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IAccountingToken} from "./interfaces/IAccountingToken.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {Q96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96, TICK_SPACING, POOL_MANAGER} from "./libraries/Constants.sol";

/// @dev OVERVIEW
/// This contract is the factory for perp markets. It creates new markets and records which markets were created by the
/// official Perp City factory.
///
/// @dev CREATION FLOW
/// Creating a market deploys two accounting-token clones, sorts them as currency0 and currency1, deploys the Perp,
/// initializes the Uniswap V4 pool, initializes accounting-token balances through the PoolManager unlock callback,
/// registers the pool's Perp in the guard hook, and marks the Perp as factory-created.

contract PerpFactory is IPerpFactory, Ownable {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    address public immutable ACCOUNTING_TOKEN_IMPL;
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    address public immutable PERP_GUARD_HOOK;
    address public immutable WITHDRAWAL_CONTROLLER_IMPL;

    /// @notice Protocol-level roles resolved live by every market's withdrawal controller.
    address public controllerAdmin;
    address public controllerGuardian;

    /// @notice Configuration seeded into each new market's withdrawal controller.
    /// @dev Defaults to an unlimited instant path (feature operationally opt-in per market: the guardian
    /// tightens a market's limits after creation) with a nonzero admin timelock so loosening is never
    /// immediate once limits are set.
    uint128 public defaultCapacity = type(uint128).max;
    uint128 public defaultRefillPerSecond = type(uint128).max;
    uint48 public defaultChallengeWindow = 0;
    uint256 public defaultControllerTimelock = 2 days;

    mapping(address => bool) public perps;

    constructor(
        address accountingTokenImpl,
        IProtocolFeeManager protocolFeeManager,
        address perpGuardHook,
        address withdrawalControllerImpl,
        address owner
    ) {
        ACCOUNTING_TOKEN_IMPL = accountingTokenImpl;
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        PERP_GUARD_HOOK = perpGuardHook;
        WITHDRAWAL_CONTROLLER_IMPL = withdrawalControllerImpl;
        _initializeOwner(owner);
        controllerAdmin = owner;
        controllerGuardian = owner;
    }

    /// @notice Rotates the protocol-level controller roles; applies to every market immediately.
    function setControllerRoles(address admin, address guardian) external onlyOwner {
        controllerAdmin = admin;
        controllerGuardian = guardian;
        emit ControllerRolesSet(admin, guardian);
    }

    /// @notice Sets the configuration seeded into controllers of markets created after this call.
    function setControllerDefaults(uint128 capacity, uint128 refillPerSecond, uint48 challengeWindow, uint256 timelock)
        external
        onlyOwner
    {
        defaultCapacity = capacity;
        defaultRefillPerSecond = refillPerSecond;
        defaultChallengeWindow = challengeWindow;
        defaultControllerTimelock = timelock;
        emit ControllerDefaultsSet(capacity, refillPerSecond, challengeWindow, timelock);
    }

    function createPerp(address owner, Modules memory modules, uint24 emaWindow, bytes32 salt)
        external
        returns (address perp)
    {
        require(emaWindow != 0, EmaWindowTooLow());

        uint256 indexX96 = modules.beacon.index();
        uint160 sqrtIndexX96 = indexX96.mulSqrt(Q96).toUint160();
        require(sqrtIndexX96 >= MIN_SQRT_PRICE_X96, StartingPriceTooLow());
        require(sqrtIndexX96 <= MAX_SQRT_PRICE_X96, StartingPriceTooHigh());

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
            new Perp(
                PROTOCOL_FEE_MANAGER, protocolFee, owner, controller, modules, poolKey, emaWindow, indexX96.toUint128()
            )
        );
        IWithdrawalController(controller)
            .initialize(
                perp,
                address(this),
                defaultCapacity,
                defaultRefillPerSecond,
                defaultChallengeWindow,
                defaultControllerTimelock
            );

        int24 tick = POOL_MANAGER.initialize(poolKey, sqrtIndexX96);
        POOL_MANAGER.unlock(abi.encode(currency0, currency1, perp));
        IPerpGuardHook(PERP_GUARD_HOOK).registerPerp(poolKey, perp);

        perps[perp] = true;

        emit PerpCreated(perp, poolId, modules, indexX96, emaWindow, protocolFee, sqrtIndexX96, tick, owner);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER), NotPoolManager());

        (address currency0, address currency1, address perp) = abi.decode(data, (address, address, address));

        IAccountingToken(currency0).initialize(perp);
        IAccountingToken(currency1).initialize(perp);

        return "";
    }
}
