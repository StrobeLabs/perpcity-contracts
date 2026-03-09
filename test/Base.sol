// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE} from "./utils/PoolManagerBytecode.sol";
import {USDC, Q96} from "../../src/libraries/Constants.sol";
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {BeaconRegistry} from "@strobe/beacons/src/BeaconRegistry.sol";
import {Perp} from "../../src/Perp.sol";
import {PerpFactory} from "../../src/PerpFactory.sol";
import {Pricing} from "../../src/modules/Pricing.sol";
import {Funding} from "../../src/modules/Funding.sol";
import {Fees} from "../../src/modules/Fees.sol";
import {MarginRatios} from "../../src/modules/MarginRatios.sol";
import {PriceImpact} from "../../src/modules/PriceImpact.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";
import {BeaconRegistry} from "@strobe/beacons/src/BeaconRegistry.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {IBeaconRegistry} from "@strobe/beacons/src/interfaces/IBeaconRegistry.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

abstract contract Base is Test {
    uint256 public constant INITIAL_INDEX = 50 * Q96;
    address public immutable FEE_CONTROLLER = makeAddr("feeController");
    uint24 public constant EMA_WINDOW = 15 minutes;

    string public name = "Test Perp";
    string public symbol = "TEST";

    address public immutable OPEN_MAKER_CALLER = makeAddr("maker");
    address public immutable MAKER_HOLDER = makeAddr("makerHolder");

    uint256 public immutable MARGIN = 200e6;
    uint128 public immutable LIQUIDITY = 1e8;
    int24 public immutable TICK_LOWER = 36870; // ~40
    int24 public immutable TICK_UPPER = 40950; // ~60
    uint128 public immutable MAX_AMT0_IN = type(uint128).max;
    uint128 public immutable MAX_AMT1_IN = type(uint128).max;

    address public owner = makeAddr("owner");

    IPoolManager public poolManager = IPoolManager(BASE_SEPOLIA_POOL_MANAGER);
    ERC20 public usdc = ERC20(USDC);

    BeaconRegistry public beaconRegistry;
    PerpFactory public perpFactory;

    Pricing public pricing;
    Funding public funding;
    Fees public fees;
    MarginRatios public marginRatios;
    PriceImpact public priceImpact;

    function setUp() public {
        // deploy pool manager & usdc
        vm.etch(BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE);
        deployCodeTo("TestnetUSDC.sol", abi.encode(owner), USDC);

        // deploy beacon registry & perp factory
        beaconRegistry = new BeaconRegistry(owner);
        perpFactory = new PerpFactory(owner, IBeaconRegistry(address(beaconRegistry)));

        // deploy modules
        pricing = new Pricing();
        funding = new Funding();
        fees = new Fees();
        marginRatios = new MarginRatios();
        priceImpact = new PriceImpact();

        // register modules
        vm.startPrank(owner);
        perpFactory.registerModule(IPerpFactory.Module.Pricing, address(pricing));
        perpFactory.registerModule(IPerpFactory.Module.Funding, address(funding));
        perpFactory.registerModule(IPerpFactory.Module.Fees, address(fees));
        perpFactory.registerModule(IPerpFactory.Module.MarginRatios, address(marginRatios));
        perpFactory.registerModule(IPerpFactory.Module.PriceImpact, address(priceImpact));
        vm.stopPrank();
    }

    function position(Perp perp, uint256 posId) public view returns (IPerp.Position memory) {
        (uint256 margin, int256 perpDelta, int256 usdDelta, int256 lastCumlFundingX96, uint24 liqMarginRatio) = perp.positions(posId);
        return IPerp.Position(margin, perpDelta, usdDelta, lastCumlFundingX96, liqMarginRatio);
    }

    function makerDetails(Perp perp, uint256 posId) public view returns (IPerp.MakerDetails memory) {
        (uint128 liquidity, int24 tickLower, int24 tickUpper, int256 lastCumlFundingBelowX96, int256 lastCumlFundingWithinX96, int256 lastCumlFundingDivSqrtPWithinX96) = perp.makerDetails(posId);
        return IPerp.MakerDetails(liquidity, tickLower, tickUpper, lastCumlFundingBelowX96, lastCumlFundingWithinX96, lastCumlFundingDivSqrtPWithinX96);
    }

    function takerDetails(Perp perp, uint256 posId) public view returns (IPerp.TakerDetails memory) {
        (uint256 lastCumlBadDebtX96, uint256 lastCumlUtilizationX96) = perp.takerDetails(posId);
        return IPerp.TakerDetails(lastCumlBadDebtX96, lastCumlUtilizationX96);
    }

    function deployAndRegisterBeacon() public returns (IBeacon beacon) {
        ECDSAVerifier verifier = new ECDSAVerifier(owner);
        beacon = new IdentityBeacon(verifier, INITIAL_INDEX);

        vm.prank(owner);
        beaconRegistry.registerBeacon(beacon);
    }

    function deployAndRegisterBeacon(uint256 initialIndex) public returns (IBeacon beacon) {
        ECDSAVerifier verifier = new ECDSAVerifier(owner);
        beacon = new IdentityBeacon(verifier, initialIndex);

        vm.prank(owner);
        beaconRegistry.registerBeacon(beacon);
    }

    function deployBeaconAndPerp() public returns (IBeacon beacon, Perp perp, PoolId poolId) {
        beacon = deployAndRegisterBeacon();
        perp = Perp(address(perpFactory.createPerp(beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol)));
        poolId = perp.POOL_ID();
    }


}