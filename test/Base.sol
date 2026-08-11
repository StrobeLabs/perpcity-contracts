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
import {WithdrawalController} from "../src/WithdrawalController.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ModuleRegistry} from "../src/ModuleRegistry.sol";
import {ProtocolFeeManager} from "../src/ProtocolFeeManager.sol";
import {Pricing} from "./mocks/Pricing.sol";
import {Funding} from "./mocks/Funding.sol";
import {Fees} from "./mocks/Fees.sol";
import {MarginRatios} from "./mocks/MarginRatios.sol";
import {PriceImpact} from "./mocks/PriceImpact.sol";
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
import "../src/libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

abstract contract Base is Test {
    using FixedPointMathLib for *;

    uint256 public constant INITIAL_INDEX = 50 * Q96;
    address public constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000002AA0);
    address public immutable FEE_RECIPIENT = makeAddr("feeRecipient");
    uint24 public constant EMA_WINDOW = 15 minutes;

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
    /// @dev forge-std derives makeAddr("owner") from this key; the invariant handler signs beacon updates with it.
    uint256 public constant OWNER_PK = uint256(keccak256(abi.encodePacked("owner")));

    /// @dev The verifier of the most recently deployed registered beacon; used to sign invariant-handler updates.
    ECDSAVerifier public ecdsaVerifier;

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

    /// @dev Shared governance timelock for every market's withdrawal controller: `owner` proposes, execution
    /// is open once matured.
    TimelockController public marketGovernor;
    address public timelockProposer;
    uint256 public constant TIMELOCK_DELAY = 2 days;

    /// @dev Permissive default so existing suites behave as they did before withdrawal limits existed.
    function openWithdrawalConfig() internal pure returns (WithdrawalConfig memory) {
        return
            WithdrawalConfig({
                capacity: type(uint128).max, refillPerSecond: type(uint128).max, challengeWindow: 1 hours
            });
    }

    function deployControllerTimelock(address proposer) internal returns (TimelockController tl) {
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        timelockProposer = proposer;
        tl = new TimelockController(TIMELOCK_DELAY, proposers, executors, address(0));
    }

    /// @dev Schedules a controller call through the timelock, waits out the delay, and executes it.
    function executeViaGovernor(address target, bytes memory data) internal {
        bytes32 salt = keccak256(abi.encode(data, block.timestamp));
        vm.prank(timelockProposer);
        marketGovernor.schedule(target, 0, data, bytes32(0), salt, TIMELOCK_DELAY);
        skip(TIMELOCK_DELAY);
        marketGovernor.execute(target, 0, data, bytes32(0), salt);
    }

    function setUp() public virtual {
        // deploy pool manager & usdc
        vm.etch(address(POOL_MANAGER), ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE);
        deployCodeTo("TestnetUSDC.sol", abi.encode(owner), USDC);

        // deploy beacon registry & perp factory
        beaconRegistry = new BeaconRegistry(owner);
        moduleRegistry = new ModuleRegistry(owner);
        accountingTokenImplementation = new AccountingToken();
        protocolFeeManager = new ProtocolFeeManager(owner);
        marketGovernor = deployControllerTimelock(owner);
        perpFactory = new PerpFactory(
            address(accountingTokenImplementation),
            protocolFeeManager,
            TEST_PERP_GUARD_HOOK,
            address(new WithdrawalController())
        );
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
        return perp.positions(posId);
    }

    function makerDetails(Perp perp, uint256 posId) public view returns (Maker memory) {
        return perp.makerDetails(posId);
    }

    function takerDetails(Perp perp, uint256 posId) public view returns (Taker memory) {
        return perp.takerDetails(posId);
    }

    function deployAndRegisterBeacon() public returns (IBeacon beacon) {
        ECDSAVerifier verifier = new ECDSAVerifier(owner);
        ecdsaVerifier = verifier;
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
        ecdsaVerifier = verifier;
        beacon = new IdentityBeacon(verifier, initialIndex);

        vm.prank(owner);
        beaconRegistry.registerBeacon(beacon);
    }

    function deployBeaconAndPerp() public returns (IBeacon beacon, Perp perp, PoolId poolId) {
        return deployBeaconAndPerp(openWithdrawalConfig());
    }

    function deployBeaconAndPerp(WithdrawalConfig memory withdrawalConfig)
        public
        returns (IBeacon beacon, Perp perp, PoolId poolId)
    {
        return deployBeaconAndPerp(
            withdrawalConfig,
            IPricing(address(pricing)),
            IFunding(address(funding)),
            IFees(address(fees)),
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(priceImpact))
        );
    }

    function deployBeaconAndPerp(
        WithdrawalConfig memory withdrawalConfig,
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
                address(marketGovernor),
                modules_,
                EMA_WINDOW,
                keccak256(abi.encode(address(this), block.timestamp, gasleft())),
                withdrawalConfig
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
        return perp.rates();
    }
}
