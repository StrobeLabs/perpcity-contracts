// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {
    Q96,
    MIN_SQRT_PRICE_X96,
    MAX_SQRT_PRICE_X96,
    TICK_SPACING,
    NULL_HOOKS,
    POOL_MANAGER
} from "./libraries/Constants.sol";

import {Perp} from "./Perp.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IAccountingToken} from "./interfaces/IAccountingToken.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract PerpFactory is IPerpFactory {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    address public immutable ACCOUNTING_TOKEN_IMPLEMENTATION;
    IProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER;

    mapping(IPerp => bool) public perps;

    constructor(address accountingTokenImplementation, IProtocolFeeManager protocolFeeManager) {
        ACCOUNTING_TOKEN_IMPLEMENTATION = accountingTokenImplementation;
        PROTOCOL_FEE_MANAGER = protocolFeeManager;
    }

    function createPerp(
        IBeacon beacon,
        IPerp.Modules memory modules,
        uint24 emaWindow,
        address owner,
        bytes32 name,
        bytes32 symbol,
        bytes32 tokenUri
    ) external returns (IPerp perp) {
        require(emaWindow != 0, EmaWindowTooLow());

        uint256 indexX96 = beacon.index();
        uint160 sqrtIndexX96 = indexX96.mulSqrt(Q96).toUint160();

        require(sqrtIndexX96 >= MIN_SQRT_PRICE_X96, StartingPriceTooLow());
        require(sqrtIndexX96 <= MAX_SQRT_PRICE_X96, StartingPriceTooHigh());

        address currency0 = LibClone.clone(ACCOUNTING_TOKEN_IMPLEMENTATION);
        address currency1 = LibClone.clone(ACCOUNTING_TOKEN_IMPLEMENTATION);
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: NULL_HOOKS
        });

        POOL_MANAGER.initialize(poolKey, sqrtIndexX96);

        perp = new Perp(
            PROTOCOL_FEE_MANAGER, modules, emaWindow, owner, name, symbol, tokenUri, indexX96.toUint128(), poolKey
        );

        POOL_MANAGER.unlock(abi.encode(currency0, currency1, perp));

        perps[perp] = true;
        emit PerpCreated(perp);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER), NotPoolManager());

        (address currency0, address currency1, address perp) = abi.decode(data, (address, address, address));

        IAccountingToken(currency0).initialize(perp);
        IAccountingToken(currency1).initialize(perp);

        return "";
    }
}
