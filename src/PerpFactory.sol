// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "./Perp.sol";
import "./libraries/Constants.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {IAccountingToken} from "./interfaces/IAccountingToken.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {IProtocolFeeTreasury} from "./interfaces/IProtocolFeeTreasury.sol";

contract PerpFactory is IPerpFactory {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    address public immutable ACCOUNTING_TOKEN_IMPLEMENTATION;
    IProtocolFeeTreasury public immutable PROTOCOL_FEE_TREASURY;

    mapping(IPerp => bool) public perps;

    constructor(address accountingTokenImplementation, IProtocolFeeTreasury protocolFeeTreasury) {
        ACCOUNTING_TOKEN_IMPLEMENTATION = accountingTokenImplementation;
        PROTOCOL_FEE_TREASURY = protocolFeeTreasury;
    }

    function createPerp(
        IBeacon beacon,
        IPricing pricing,
        IFunding funding,
        IFees fees,
        IMarginRatios marginRatios,
        IPriceImpact priceImpact,
        uint24 emaWindow,
        address feeController,
        string calldata name,
        string calldata symbol
    ) external returns (IPerp perp) {
        require(emaWindow != 0, EmaWindowTooLow());

        uint256 beaconIndexX96 = beacon.index();
        uint160 sqrtIndexX96 = beaconIndexX96.mulSqrt(Q96).toUint160();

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
            PROTOCOL_FEE_TREASURY,
            beacon,
            pricing,
            funding,
            fees,
            marginRatios,
            priceImpact,
            emaWindow,
            feeController,
            name,
            symbol,
            beaconIndexX96.toUint128(),
            poolKey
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
