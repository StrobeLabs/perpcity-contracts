// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Q96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96, TICK_SPACING, POOL_MANAGER} from "./libraries/Constants.sol";

import {Perp} from "./Perp.sol";
import "./libraries/SharedStructs.sol";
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

contract PerpFactory is IPerpFactory {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    address public immutable ACCOUNTING_TOKEN_IMPLEMENTATION;
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;
    address public immutable PERP_GUARD_HOOK;

    mapping(address => bool) public perps;

    constructor(address accountingTokenImplementation, IProtocolFeeManager protocolFeeManager, address perpGuardHook) {
        ACCOUNTING_TOKEN_IMPLEMENTATION = accountingTokenImplementation;
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
        PERP_GUARD_HOOK = perpGuardHook;
    }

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
        address currency0 =
            LibClone.cloneDeterministic(ACCOUNTING_TOKEN_IMPLEMENTATION, keccak256(abi.encode(baseSalt, uint256(0))));
        address currency1 =
            LibClone.cloneDeterministic(ACCOUNTING_TOKEN_IMPLEMENTATION, keccak256(abi.encode(baseSalt, uint256(1))));
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(PERP_GUARD_HOOK)
        });

        perp = address(
            new Perp(
                PROTOCOL_FEE_MANAGER, owner, name, symbol, tokenUri, modules, poolKey, emaWindow, indexX96.toUint128()
            )
        );

        IPerpGuardHook(PERP_GUARD_HOOK).registerPerp(poolKey, perp);
        int24 tick = POOL_MANAGER.initialize(poolKey, sqrtIndexX96);

        POOL_MANAGER.unlock(abi.encode(currency0, currency1, perp));

        perps[perp] = true;

        PoolId poolId = poolKey.toId();
        uint256 protocolFee = PROTOCOL_FEE_MANAGER.protocolFee();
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
