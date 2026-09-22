// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {WithdrawalGovernance} from "./utils/WithdrawalGovernance.sol";
import {ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE} from "./utils/PoolManagerBytecode.sol";
import {USDC, Q96, WAD, POOL_MANAGER} from "src/libraries/Constants.sol";
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {Perp} from "src/Perp.sol";
import {AccountingToken} from "src/AccountingToken.sol";
import {PerpFactory} from "src/PerpFactory.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {ProtocolFeeManager} from "src/ProtocolFeeManager.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {Funding} from "src/modules/Funding.sol";
import {Fees} from "src/modules/Fees.sol";
import {MarginRatios} from "src/modules/MarginRatios.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {IPricing} from "src/interfaces/modules/IPricing.sol";
import {IFunding} from "src/interfaces/modules/IFunding.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {IMarginRatios} from "src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {BeaconRegistry} from "@strobe/beacons/src/BeaconRegistry.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import "src/libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Constants} from "./utils/Constants.sol";
import {SwapFeeUtils} from "./utils/SwapFeeUtils.sol";

abstract contract Base is WithdrawalGovernance, Constants, SwapFeeUtils {
    uint256 public constant INITIAL_INDEX = 50 * Q96;
    address public constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000002AA0);
    address public immutable FEE_RECIPIENT = makeAddr("feeRecipient");
    uint24 public constant EMA_WINDOW = 15 minutes;

    address public immutable OPEN_MAKER_CALLER = makeAddr("maker");
    address public immutable MAKER_HOLDER = makeAddr("makerHolder");
    uint128 public immutable MAKER_MARGIN = 200e6;
    uint128 public immutable LIQUIDITY = 1e8;
    int24 public immutable TICK_LOWER = 36870; // ~40
    int24 public immutable TICK_UPPER = 40950; // ~60

    address public immutable OPEN_TAKER_CALLER = makeAddr("taker");
    address public immutable TAKER_HOLDER = makeAddr("takerHolder");
    uint128 public immutable TAKER_MARGIN = 10e6;
    uint128 public immutable MIN_TAKER_MARGIN = 5e6;
    int256 public constant TAKER_LONG_PERP_DELTA = 0.4e6;
    uint128 public immutable MAX_AMT0_IN = type(uint128).max;
    uint128 public immutable MAX_AMT1_IN = type(uint128).max;

    uint256 public immutable PROTOCOL_FEE = 0.0001e6; // 0.01%
    address public owner = makeAddr("owner");
    BeaconRegistry public beaconRegistry;
    PerpFactory public perpFactory;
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
        pricing = new Pricing(owner, 0.1e18);
        funding = new Funding(owner, WAD, WAD);
        fees = new Fees(
            owner, 0.0001e6, 0.001e6, Fees.LpFeeConfig(0.01e6, 0.01e6, 1, 0, 1e6), 0.8e18, 0.0125e18, 0.45e18, 0.01e6
        );
        marginRatios = new MarginRatios(
            owner,
            uint48(TIMELOCK_DELAY),
            MarginRatios.Ratios(1e6, 0.9e6, 0.8e6),
            MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
        priceImpact = new PriceImpact(owner, 0.1e18);

        vm.prank(owner);
        protocolFeeManager.setProtocolFee(PROTOCOL_FEE);
    }

    function position(Perp perp, uint256 posId) public view returns (Position memory) {
        return perp.positions(posId);
    }

    function makerDetails(Perp perp, uint256 posId) public view returns (Maker memory) {
        return perp.makerDetails(posId);
    }

    function deployAndRegisterBeacon() public returns (IBeacon beacon) {
        return deployAndRegisterBeacon(INITIAL_INDEX);
    }

    function deployAndRegisterBeacon(uint256 initialIndex) public returns (IBeacon beacon) {
        ECDSAVerifier verifier;
        (beacon, verifier) = _deployBeacon(initialIndex);
        vm.prank(owner);
        beaconRegistry.registerBeacon(beacon);
    }

    function _deployBeacon(uint256 initialIndex) internal returns (IBeacon beacon, ECDSAVerifier verifier) {
        verifier = new ECDSAVerifier(owner, BINDER);
        beacon = new IdentityBeacon(verifier, initialIndex);
        vm.prank(BINDER);
        verifier.bind(address(beacon));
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
                LATENCY,
                keccak256(abi.encode(address(this), block.timestamp, gasleft())),
                withdrawalConfig
            )
        );
        poolId = perp.POOL_ID();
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
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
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
                holder: holder,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 1,
                maxTotalFee: boundUSwapFee(perpDelta),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }
}
