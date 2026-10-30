// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { IdentityBeacon } from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import { ECDSAVerifier } from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IPerpFactory } from "src/interfaces/IPerpFactory.sol";
import { IFees } from "src/interfaces/modules/IFees.sol";
import { USDC, WAD, POOL_MANAGER } from "src/libraries/Constants.sol";
import { Modules, WithdrawalConfig } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";
import { Funding } from "src/modules/Funding.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Pricing } from "src/modules/Pricing.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";
import { ProtocolFeeManager } from "src/ProtocolFeeManager.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { FlatFees } from "./../mocks/Fees.sol";
import { IPerpMockExtension } from "./../mocks/IPerpMock.sol";
import { ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE } from "./../mocks/PoolManagerBytecode.sol";
import { SwapFeeUtils } from "./../utils/SwapFeeUtils.sol";
import { TestnetUSDC } from "./../utils/TestnetUSDC.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { ActorManager } from "./handlers/ActorManager.sol";
import { Hevm } from "./Hevm.sol";
import { Store } from "./Store/Store.sol";

/// @dev Test-framework-free market deployment for the Echidna invariant harness.
abstract contract Setup is Hevm, SwapFeeUtils {
    address internal constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000002AA0);
    uint24 internal constant EMA_WINDOW = 15 minutes;
    uint32 internal constant LATENCY = 24 hours;
    uint64 internal constant EXPIRE_AFTER = 30 days;
    uint256 internal constant PROTOCOL_FEE = 0.0001e6; // 0.01%
    uint256 internal constant TIMELOCK_DELAY = 2 days;
    uint256 internal constant OWNER_PK = uint256(keccak256(abi.encodePacked("owner")));
    bytes32 internal constant PERP_SALT = bytes32(uint256(1));
    uint256 internal constant INITIAL_TVL_CAP = 500_000e6;
    uint256 internal constant PRICE_IMPACT_BOUND = 0.1e18;

    address internal owner;
    address internal FEE_RECIPIENT;
    address internal binder;
    address internal governor;

    TimelockController internal marketGovernor;
    ProtocolFeeManager internal protocolFeeManager;
    IPerpFactory internal perpFactory;
    IPerp internal perp;
    WithdrawalController internal controller;
    IdentityBeacon internal beacon;
    ECDSAVerifier internal verifier;
    IFees internal baseFees;
    IFees internal longUtilProbeFees;
    IFees internal shortUtilProbeFees;

    Store internal store;
    ActorManager internal actors;
    IPerpMockExtension internal logic;

    uint256 internal initialNextPosId;
    uint256 internal initialPerpUsdc;

    function setup() internal virtual {
        owner = hevm.addr(OWNER_PK);
        hevm.label(owner, "owner");
        FEE_RECIPIENT = _deriveAddr("feeRecipient");
        binder = _deriveAddr("binder");

        hevm.etch(address(POOL_MANAGER), ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE);
        _etchWithConstructor(type(TestnetUSDC).creationCode, abi.encode(owner), USDC);

        AccountingToken accountingTokenImplementation = new AccountingToken();
        protocolFeeManager = new ProtocolFeeManager(owner);
        marketGovernor = _deployControllerTimelock(owner);
        perpFactory = IPerpFactory(
            _deployArtifact(
                "PerpFactory.sol:PerpFactory",
                abi.encode(
                    address(accountingTokenImplementation),
                    protocolFeeManager,
                    TEST_PERP_GUARD_HOOK,
                    address(new WithdrawalController()),
                    _deployArtifact("Perp.sol:Perp", "")
                )
            )
        );
        _etchWithConstructor(type(PerpGuardHook).creationCode, abi.encode(address(perpFactory)), TEST_PERP_GUARD_HOOK);

        hevm.prank(owner);
        protocolFeeManager.setProtocolFee(PROTOCOL_FEE);

        (beacon, verifier) = _deployBeacon(INITIAL_INDEX);

        // The LP curve is non-flat so per-segment liquidity changes the rate. volatilityScaler stays 0 because
        // FlowAccounting quotes fees() with zero prices; maxFeeMultiplier == 1e6 preserves the 1% max.
        // Stored so utilization probes can swap the module out and restore it.
        baseFees = new Fees(
            owner, 0.0001e6, 0.001e6, Fees.LpFeeConfig(0.01e6, 0.001e6, 2e8, 0, 1e6), 0.8e18, 0.0125e18, 0.45e18, 0.01e6
        );
        longUtilProbeFees = new FlatFees(0, 0, 0, 1e18, 0, 0);
        shortUtilProbeFees = new FlatFees(0, 0, 0, 0, 1e18, 0);

        Modules memory modules = Modules({
            beacon: beacon,
            fees: baseFees,
            funding: new Funding(owner, WAD, WAD),
            marginRatios: new MarginRatios(
                owner,
                uint48(TIMELOCK_DELAY),
                MarginRatios.Ratios(1e6, 0.9e6, 0.8e6),
                MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
            ),
            priceImpact: new PriceImpact(owner, PRICE_IMPACT_BOUND),
            pricing: new Pricing(owner, 0.1e18)
        });
        WithdrawalConfig memory withdrawalConfig =
            WithdrawalConfig({ capacity: 20_000e6, refillPerSecond: 50e6, challengeWindow: 1 hours });
        perp = IPerp(
            perpFactory.createPerp(
                FEE_RECIPIENT, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, withdrawalConfig
            )
        );
        (,, uint24 nativeProtocolFee, uint24 nativeLpFee) = StateLibrary.getSlot0(POOL_MANAGER, perp.poolId());
        require(nativeProtocolFee == 0 && nativeLpFee == 0, "Setup: native pool fees must be zero");
        controller = WithdrawalController(perp.withdrawalController());
        governor = address(marketGovernor);

        hevm.prank(FEE_RECIPIENT);
        perp.lowerTvlCap(INITIAL_TVL_CAP);

        hevm.prank(FEE_RECIPIENT);
        perp.setPermissionlessDonationsEnabled(true);

        address[] memory initialActors = new address[](4);
        initialActors[0] = _deriveAddr("alice");
        initialActors[1] = _deriveAddr("bob");
        initialActors[2] = _deriveAddr("carol");
        initialActors[3] = _deriveAddr("dave");
        actors = new ActorManager(initialActors);
        store = new Store();
        logic = IPerpMockExtension(_deployArtifact("PerpMock.sol:PerpMock", ""));

        initialNextPosId = perp.nextPosId();
        initialPerpUsdc = SafeTransferLib.balanceOf(USDC, address(perp));
    }

    function _deriveAddr(string memory name) internal returns (address derived) {
        derived = hevm.addr(uint256(keccak256(abi.encodePacked(name))));
        hevm.label(derived, name);
    }

    function _deployArtifact(string memory artifact, bytes memory args) internal returns (address deployed) {
        bytes memory initCode = abi.encodePacked(hevm.getCode(artifact), args);
        assembly ("memory-safe") {
            deployed := create(0, add(initCode, 0x20), mload(initCode))
        }
        require(deployed != address(0), "Setup: artifact deploy failed");
    }

    function _etchWithConstructor(bytes memory creationCode, bytes memory args, address where) internal {
        hevm.etch(where, abi.encodePacked(creationCode, args));
        (bool success, bytes memory runtimeBytecode) = where.call("");
        require(success, "Setup: constructor of etched artifact failed");
        hevm.etch(where, runtimeBytecode);
    }

    function _deployControllerTimelock(address proposer) internal returns (TimelockController tl) {
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        tl = new TimelockController(TIMELOCK_DELAY, proposers, executors, address(0));
    }

    function _deployBeacon(uint256 initialIndex) internal returns (IdentityBeacon beacon_, ECDSAVerifier verifier_) {
        verifier_ = new ECDSAVerifier(owner, binder);
        beacon_ = new IdentityBeacon(verifier_, initialIndex);
        hevm.prank(binder);
        verifier_.bind(address(beacon_));
    }

    function _deadline() internal view returns (uint64) {
        return uint64(block.timestamp + EXPIRE_AFTER);
    }
}
