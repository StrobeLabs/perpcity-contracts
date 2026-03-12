// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "./Perp.sol";
import {IPerpFactory} from "./interfaces/IPerpFactory.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "./interfaces/modules/IPriceImpact.sol";
import {IPricing} from "./interfaces/modules/IPricing.sol";
import {IFunding} from "./interfaces/modules/IFunding.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IBeaconRegistry} from "@strobe/beacons/src/interfaces/IBeaconRegistry.sol";
import {IPerp} from "./interfaces/IPerp.sol";
import "./libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {AccountingToken} from "./AccountingToken.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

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
        if (!BEACON_REGISTRY.isBeaconRegistered(beacon)) revert BeaconNotRegistered();
        if (!modules[Module.Pricing][address(pricing)]) revert ModuleNotRegistered();
        if (!modules[Module.Funding][address(funding)]) revert ModuleNotRegistered();
        if (!modules[Module.Fees][address(fees)]) revert ModuleNotRegistered();
        if (!modules[Module.MarginRatios][address(marginRatios)]) revert ModuleNotRegistered();
        if (!modules[Module.PriceImpact][address(priceImpact)]) revert ModuleNotRegistered();

        if (emaWindow == 0) revert EmaWindowTooLow();

        uint256 beaconIndexX96 = beacon.index();
        uint160 sqrtIndexX96 = beaconIndexX96.mulSqrt(Q96).toUint160();

        if (sqrtIndexX96 < MIN_SQRT_PRICE_X96) revert StartingPriceTooLow();
        if (sqrtIndexX96 > MAX_SQRT_PRICE_X96) revert StartingPriceTooHigh();

        // currency0 will always represent perp contracts and currency1 will always represent usd
        address currency0 = address(new AccountingToken());
        address currency1 = address(new AccountingToken());
        // assign smaller address to currency0 and larger address to currency1 to match Uniswap's expected format
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

        // create pool key with a zero fee and no hook address since this contract will use donate() for custom fees
        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: NULL_HOOKS
        });

        POOL_MANAGER.initialize(poolKey, sqrtIndexX96);
        
        perp = new Perp(this, beacon, pricing, funding, fees, marginRatios, priceImpact, emaWindow, feeController, name, symbol, beaconIndexX96.toUint128(), poolKey);

        assembly {
            tstore(0, currency0)
            tstore(1, currency1)
            tstore(2, perp)
        }

        POOL_MANAGER.unlock("");

        perps[perp] = true;
        emit PerpCreated(perp);
    }

    function registerModule(Module moduleType, address module) external onlyOwner {
        modules[moduleType][module] = true;
        emit ModuleRegistered(moduleType, module);
    }

    function setProtocolFee(uint256 newProtocolFee) external onlyOwner {
        if (newProtocolFee > MAX_PROTOCOL_FEE) revert ProtocolFeeTooHigh();
        _protocolFee = newProtocolFee;
        emit ProtocolFeeSet(newProtocolFee);
    }

    function collectProtocolFees(address recipient) external onlyOwner {
        SafeTransferLib.safeTransferAll(USDC, recipient);
    }

    function unlockCallback(bytes calldata) external returns(bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();

        address currency0;
        address currency1;
        address perp;

        assembly {
            currency0 := tload(0)
            currency1 := tload(1)
            perp := tload(2)
        }

        AccountingToken(currency0).initialize(perp);
        AccountingToken(currency1).initialize(perp);

        return "";
    }
}
