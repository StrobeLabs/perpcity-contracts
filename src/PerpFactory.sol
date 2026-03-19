// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "./Perp.sol";
import "./libraries/Constants.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {AccountingToken} from "./AccountingToken.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {IBeaconRegistry} from "@strobe/beacons/src/interfaces/IBeaconRegistry.sol";

contract PerpFactory is IPerpFactory, Ownable {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    IBeaconRegistry public immutable BEACON_REGISTRY;

    mapping(Module => mapping(address => bool)) public modules;
    mapping(IPerp => bool) public perps;

    uint256 private _protocolFee;

    constructor(address owner, IBeaconRegistry beaconRegistry) {
        _initializeOwner(owner);
        BEACON_REGISTRY = beaconRegistry;
    }

    function protocolFee() external view returns (uint256) {
        return _protocolFee;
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
        require(BEACON_REGISTRY.isBeaconRegistered(beacon), BeaconNotRegistered());
        require(modules[Module.Pricing][address(pricing)], ModuleNotRegistered());
        require(modules[Module.Funding][address(funding)], ModuleNotRegistered());
        require(modules[Module.Fees][address(fees)], ModuleNotRegistered());
        require(modules[Module.MarginRatios][address(marginRatios)], ModuleNotRegistered());
        require(modules[Module.PriceImpact][address(priceImpact)], ModuleNotRegistered());

        require(emaWindow != 0, EmaWindowTooLow());

        uint256 beaconIndexX96 = beacon.index();
        uint160 sqrtIndexX96 = beaconIndexX96.mulSqrt(Q96).toUint160();

        require(sqrtIndexX96 >= MIN_SQRT_PRICE_X96, StartingPriceTooLow());
        require(sqrtIndexX96 <= MAX_SQRT_PRICE_X96, StartingPriceTooHigh());

        address currency0 = address(new AccountingToken());
        address currency1 = address(new AccountingToken());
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
            this,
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

    function registerModule(Module moduleType, address module) external onlyOwner {
        modules[moduleType][module] = true;
        emit ModuleRegistered(moduleType, module);
    }

    function setProtocolFee(uint256 newProtocolFee) external onlyOwner {
        require(newProtocolFee <= MAX_PROTOCOL_FEE, ProtocolFeeTooHigh());
        _protocolFee = newProtocolFee;
        emit ProtocolFeeSet(newProtocolFee);
    }

    function collectProtocolFees(address recipient) external onlyOwner {
        SafeTransferLib.safeTransferAll(USDC, recipient);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER), NotPoolManager());

        (address currency0, address currency1, address perp) = abi.decode(data, (address, address, address));

        AccountingToken(currency0).initialize(perp);
        AccountingToken(currency1).initialize(perp);

        return "";
    }
}
