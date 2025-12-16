// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE} from "../utils/PoolManagerBytecode.sol";
import {PerpManager} from "../../src/PerpManager.sol";
import {BeaconRegistry} from "../../src/beacons/BeaconRegistry.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {OwnableBeacon} from "../../src/beacons/ownable/OwnableBeacon.sol";
import {Fees} from "../../src/modules/Fees.sol";
import {MarginRatios} from "../../src/modules/MarginRatios.sol";
import {Lockup} from "../../src/modules/Lockup.sol";
import {SqrtPriceImpactLimit} from "../../src/modules/SqrtPriceImpactLimit.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {TestnetUSDC} from "../utils/TestnetUSDC.sol";
import {IBeacon} from "../../src/interfaces/beacons/IBeacon.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";

abstract contract PerpManagerTestBase is Test {
    struct Environment {
        uint256 initialBeaconIndexX96;
        uint16 initialBeaconCardinalityCap;
        bool registerBeacon;
        bool registerFees;
        bool registerMarginRatios;
        bool registerLockup;
        bool registerSqrtPriceImpactLimit;
        bool createPerp;
        address perpCreator;
        uint160 startingSqrtPriceX96;
    }

    IPoolManager public poolManager = IPoolManager(BASE_SEPOLIA_POOL_MANAGER);
    ERC20 public usdc = ERC20(USDC);

    BeaconRegistry public beaconRegistry;
    PerpManager public perpManager;

    Fees public fees;
    MarginRatios public marginRatios;
    Lockup public lockup;
    SqrtPriceImpactLimit public sqrtPriceImpactLimit;

    address public owner = makeAddr("owner");

    /* SETUP */

    function setUp() public {
        // deploy pool manager
        vm.etch(BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE);

        // deploy usdc
        deployCodeTo("TestnetUSDC.sol", USDC);

        // deploy beacon registry
        beaconRegistry = new BeaconRegistry(owner);

        // deploy perp manager
        perpManager = new PerpManager(owner, beaconRegistry);

        // deploy modules
        fees = new Fees(address(perpManager));
        marginRatios = new MarginRatios();
        lockup = new Lockup();
        sqrtPriceImpactLimit = new SqrtPriceImpactLimit();
    }

    function environment(Environment memory env) internal returns (address beacon, PoolId perpId) {
        beacon = address(new OwnableBeacon(owner, env.initialBeaconIndexX96, env.initialBeaconCardinalityCap));

        vm.startPrank(owner);
        if (env.registerBeacon) beaconRegistry.registerBeacon(IBeacon(beacon));
        if (env.registerFees) perpManager.registerFeesModule(fees);
        if (env.registerMarginRatios) perpManager.registerMarginRatiosModule(marginRatios);
        if (env.registerLockup) perpManager.registerLockupPeriodModule(lockup);
        if (env.registerSqrtPriceImpactLimit) perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
        vm.stopPrank();

        vm.prank(env.perpCreator);
        perpId = perpManager.createPerp(IPerpManager.CreatePerpParams({
            beacon: beacon,
            fees: fees,
            marginRatios: marginRatios,
            lockupPeriod: lockup,
            sqrtPriceImpactLimit: sqrtPriceImpactLimit,
            startingSqrtPriceX96: env.startingSqrtPriceX96
        }));
    }

    /* UTILITY */

    /// @dev via ir sometimes caches the block.timestamp
    ///      call this.time() to get an up to date value
    function time() external view returns (uint256) {
        return block.timestamp;
    }

    function slot0(PoolId perpId) internal view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee) {
        (sqrtPriceX96, tick, protocolFee, lpFee) = StateLibrary.getSlot0(poolManager, perpId);
    }

    function config(PoolId perpId) internal view returns (IPerpManager.PerpConfig memory perpConfig) {
        (perpConfig.key, perpConfig.creator, perpConfig.vault, perpConfig.beacon, perpConfig.fees, perpConfig.marginRatios, perpConfig.lockupPeriod, perpConfig.sqrtPriceImpactLimit) = perpManager.cfgs(perpId);
    }
}