// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE} from "./utils/PoolManagerBytecode.sol";
import {USDC, Q96, POOL_MANAGER} from "../src/libraries/Constants.sol";
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {Perp} from "../src/Perp.sol";
import {AccountingToken} from "../src/AccountingToken.sol";
import {PerpFactory} from "../src/PerpFactory.sol";
import {ModuleRegistry} from "../src/ModuleRegistry.sol";
import {ProtocolFeeManager} from "../src/ProtocolFeeManager.sol";
import {Pricing} from "../src/modules/Pricing.sol";
import {Funding} from "../src/modules/Funding.sol";
import {Fees} from "../src/modules/Fees.sol";
import {MarginRatios} from "../src/modules/MarginRatios.sol";
import {PriceImpact} from "../src/modules/PriceImpact.sol";
import {IPricing} from "../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../src/interfaces/modules/IFunding.sol";
import {IFees} from "../src/interfaces/modules/IFees.sol";
import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../src/interfaces/modules/IPriceImpact.sol";
import {BeaconRegistry} from "@strobe/beacons/src/BeaconRegistry.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import "../src/libraries/Errors.sol";
import "../src/libraries/SharedStructs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

abstract contract Base is Test {
    using FixedPointMathLib for *;

    uint256 public constant MAX_PROTOCOL_FEE = 0.02e6; // 2%
    uint256 public constant INITIAL_INDEX = 50 * Q96;
    address public constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000000aa0);
    address public immutable FEE_RECIPIENT = makeAddr("feeRecipient");
    uint24 public constant EMA_WINDOW = 15 minutes;

    string public constant MARKET_NAME = "Test Perp";
    string public constant MARKET_SYMBOL = "TEST";
    string public constant MARKET_TOKEN_URI = "test-uri";

    address public immutable OPEN_MAKER_CALLER = makeAddr("maker");
    address public immutable MAKER_HOLDER = makeAddr("makerHolder");
    uint128 public immutable MAKER_MARGIN = 200e6;
    uint128 public immutable LIQUIDITY = 1e8;
    uint128 public immutable EXTRA_LIQUIDITY = 5e8;
    int24 public immutable TICK_LOWER = 36870; // ~40
    int24 public immutable TICK_UPPER = 40950; // ~60

    address public immutable OPEN_TAKER_CALLER = makeAddr("taker");
    address public immutable TAKER_HOLDER = makeAddr("takerHolder");
    uint128 public immutable TAKER_MARGIN = 10e6;
    uint128 public immutable MIN_TAKER_MARGIN = 5e6;
    int256 public immutable TAKER_LONG_PERP_DELTA = 0.4e6;
    int256 public immutable TAKER_SHORT_PERP_DELTA = -0.4e6;
    int256 public immutable MEDIUM_LONG_PERP_DELTA = 0.8e6;
    int256 public immutable MEDIUM_SHORT_PERP_DELTA = -0.8e6;
    int256 public immutable LARGE_LONG_PERP_DELTA = 1.2e6;
    int256 public immutable LARGE_SHORT_PERP_DELTA = -1.2e6;

    uint128 public immutable MAX_AMT0_OUT = type(uint128).max;
    uint128 public immutable MIN_AMT1_OUT = type(uint128).max;
    uint128 public immutable MAX_AMT0_IN = type(uint128).max;
    uint128 public immutable MAX_AMT1_IN = type(uint128).max;

    uint256 public immutable PROTOCOL_FEE = 0.0001e6; // 0.01%

    address public owner = makeAddr("owner");

    IPoolManager public poolManager = IPoolManager(address(POOL_MANAGER));
    ERC20 public usdc = ERC20(USDC);

    BeaconRegistry public beaconRegistry;
    PerpFactory public perpFactory;
    ModuleRegistry public moduleRegistry;
    ProtocolFeeManager public protocolFeeManager;
    AccountingToken public accountingTokenImplementation;

    Pricing public pricing;
    Funding public funding;
    Fees public fees;
    MarginRatios public marginRatios;
    PriceImpact public priceImpact;

    function setUp() public virtual {
        // deploy pool manager & usdc
        vm.etch(address(POOL_MANAGER), ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE);
        deployCodeTo("TestnetUSDC.sol", abi.encode(owner), USDC);

        // deploy beacon registry & perp factory
        beaconRegistry = new BeaconRegistry(owner);
        moduleRegistry = new ModuleRegistry(owner);
        accountingTokenImplementation = new AccountingToken();
        protocolFeeManager = new ProtocolFeeManager(owner, MAX_PROTOCOL_FEE);
        perpFactory =
            new PerpFactory(address(accountingTokenImplementation), protocolFeeManager, IHooks(TEST_PERP_GUARD_HOOK));
        deployCodeTo("PerpGuardHook.sol", abi.encode(address(perpFactory)), TEST_PERP_GUARD_HOOK);

        // deploy modules
        pricing = new Pricing();
        funding = new Funding();
        fees = new Fees();
        marginRatios = new MarginRatios();
        priceImpact = new PriceImpact();

        vm.prank(owner);
        protocolFeeManager.setProtocolFee(PROTOCOL_FEE);
    }

    function position(Perp perp, uint256 posId) public view returns (Position memory) {
        (
            BalanceDelta delta,
            uint128 margin,
            uint24 liqMarginRatio,
            uint24 backstopMarginRatio,
            int256 lastCumlFundingX96
        ) = perp.positions(posId);
        return Position(delta, margin, liqMarginRatio, backstopMarginRatio, lastCumlFundingX96);
    }

    function makerDetails(Perp perp, uint256 posId) public view returns (Maker memory) {
        (
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 lastLongUtilEarningsX96,
            uint256 lastShortUtilEarningsX96,
            Capacity memory cap,
            MakerFunding memory lastCumlFunding
        ) = perp.makerDetails(posId);
        return
            Maker(
                tickLower, tickUpper, liquidity, lastLongUtilEarningsX96, lastShortUtilEarningsX96, cap, lastCumlFunding
            );
    }

    function takerDetails(Perp perp, uint256 posId) public view returns (Taker memory) {
        (uint256 lastLongUtilPaymentsX96, uint256 lastShortUtilPaymentsX96) = perp.takerDetails(posId);
        return Taker(lastLongUtilPaymentsX96, lastShortUtilPaymentsX96);
    }

    function deployAndRegisterBeacon() public returns (IBeacon beacon) {
        ECDSAVerifier verifier = new ECDSAVerifier(owner);
        beacon = new IdentityBeacon(verifier, INITIAL_INDEX);

        vm.prank(owner);
        beaconRegistry.registerBeacon(beacon);
    }

    function deployUnregisteredBeacon() public returns (IBeacon beacon) {
        ECDSAVerifier verifier = new ECDSAVerifier(owner);
        beacon = new IdentityBeacon(verifier, INITIAL_INDEX);
    }

    function deployAndRegisterBeacon(uint256 initialIndex) public returns (IBeacon beacon) {
        ECDSAVerifier verifier = new ECDSAVerifier(owner);
        beacon = new IdentityBeacon(verifier, initialIndex);

        vm.prank(owner);
        beaconRegistry.registerBeacon(beacon);
    }

    function deployBeaconAndPerp() public returns (IBeacon beacon, Perp perp, PoolId poolId) {
        return deployBeaconAndPerp(
            IPricing(address(pricing)),
            IFunding(address(funding)),
            IFees(address(fees)),
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(priceImpact))
        );
    }

    function deployBeaconAndPerp(
        IPricing pricing_,
        IFunding funding_,
        IFees fees_,
        IMarginRatios marginRatios_,
        IPriceImpact priceImpact_
    ) public returns (IBeacon beacon, Perp perp, PoolId poolId) {
        beacon = deployAndRegisterBeacon();
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: fees_,
            funding: funding_,
            marginRatios: marginRatios_,
            priceImpact: priceImpact_,
            pricing: pricing_
        });
        perp = Perp(
            perpFactory.createPerp(
                FEE_RECIPIENT,
                MARKET_NAME,
                MARKET_SYMBOL,
                MARKET_TOKEN_URI,
                modules_,
                EMA_WINDOW,
                keccak256(abi.encode(address(this), block.timestamp, gasleft()))
            )
        );
        poolId = perp.POOL_ID();
    }

    function openMaker(Perp perp) public returns (uint256 posId) {
        posId = openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);
    }

    function openMaker(
        Perp perp,
        address caller,
        address holder,
        uint128 margin,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper
    ) public returns (uint256 posId) {
        deal(USDC, caller, margin);
        vm.startPrank(caller);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );
        vm.stopPrank();
    }

    function openTaker(Perp perp, address caller, address holder, uint128 margin, int256 perpDelta)
        public
        returns (uint256 posId)
    {
        deal(USDC, caller, margin);
        vm.startPrank(caller);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: holder, margin: margin, perpDelta: perpDelta, amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 1
            })
        );
        vm.stopPrank();
    }

    function rates(Perp perp) public view returns (Rates memory) {
        (int88 fundingPerDay, uint64 longUtilFeePerDay, uint64 shortUtilFeePerDay, uint40 lastTouch) = perp.rates();
        return Rates(fundingPerDay, longUtilFeePerDay, shortUtilFeePerDay, lastTouch);
    }
}
