// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Hevm} from "./Hevm.sol";
import {ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE} from "../utils/PoolManagerBytecode.sol";
import {TestnetUSDC} from "../utils/TestnetUSDC.sol";
import {USDC, Q96, POOL_MANAGER} from "../../src/libraries/Constants.sol";
import {Perp} from "../../src/Perp.sol";
import {AccountingToken} from "../../src/AccountingToken.sol";
import {PerpFactory} from "../../src/PerpFactory.sol";
import {PerpGuardHook} from "../../src/PerpGuardHook.sol";
import {WithdrawalController} from "../../src/WithdrawalController.sol";
import {ProtocolFeeManager} from "../../src/ProtocolFeeManager.sol";
import {Pricing} from "../mocks/Pricing.sol";
import {Funding} from "../mocks/Funding.sol";
import {Fees} from "../mocks/Fees.sol";
import {MarginRatios} from "../mocks/MarginRatios.sol";
import {PriceImpact} from "../mocks/PriceImpact.sol";
import {IPricing} from "../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../src/interfaces/modules/IFunding.sol";
import {IFees} from "../../src/interfaces/modules/IFees.sol";
import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Store} from "./Store/Store.sol";
import {ActorManager} from "./handlers/ActorManager.sol";
import {Modules, WithdrawalConfig} from "../../src/libraries/Structs.sol";

/// @dev Test-framework-free market deployment for Foundry and Echidna invariant harnesses.
abstract contract Setup is Hevm {
    uint256 internal constant INITIAL_INDEX = 50 * Q96;
    address internal constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000002AA0);
    uint24 internal constant EMA_WINDOW = 15 minutes;
    uint32 internal constant LATENCY = 24 hours;
    uint64 internal constant EXPIRE_AFTER = 30 days;
    uint256 internal constant PROTOCOL_FEE = 0.0001e6; // 0.01%
    uint256 internal constant TIMELOCK_DELAY = 2 days;
    uint256 internal constant OWNER_PK = uint256(keccak256(abi.encodePacked("owner")));
    bytes32 internal constant PERP_SALT = bytes32(uint256(1));
    uint256 internal constant INITIAL_TVL_CAP = 500_000e6;

    address internal owner;
    address internal FEE_RECIPIENT;
    address internal binder;
    address internal guardian;
    address internal governor;

    TimelockController internal marketGovernor;
    ProtocolFeeManager internal protocolFeeManager;
    PerpFactory internal perpFactory;
    Perp internal perp;
    WithdrawalController internal controller;
    IdentityBeacon internal beacon;
    ECDSAVerifier internal verifier;

    Store internal store;
    ActorManager internal actors;

    uint256 internal initialNextPosId;
    uint256 internal initialPerpUsdc;

    function setup() internal virtual {
        owner = hevm.addr(OWNER_PK);
        hevm.label(owner, "owner");
        FEE_RECIPIENT = _deriveAddr("feeRecipient");
        binder = _deriveAddr("binder");

        hevm.etch(address(POOL_MANAGER), ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE);
        _etchWithConstructor("TestnetUSDC.sol", abi.encode(owner), USDC);

        AccountingToken accountingTokenImplementation = new AccountingToken();
        protocolFeeManager = new ProtocolFeeManager(owner);
        marketGovernor = _deployControllerTimelock(owner);
        perpFactory = new PerpFactory(
            address(accountingTokenImplementation),
            protocolFeeManager,
            TEST_PERP_GUARD_HOOK,
            address(new WithdrawalController())
        );
        _etchWithConstructor("PerpGuardHook.sol", abi.encode(address(perpFactory)), TEST_PERP_GUARD_HOOK);

        Pricing pricing = new Pricing();
        Funding funding = new Funding();
        Fees fees = new Fees();
        MarginRatios marginRatios = new MarginRatios();
        PriceImpact priceImpact = new PriceImpact();

        hevm.prank(owner);
        protocolFeeManager.setProtocolFee(PROTOCOL_FEE);

        (beacon, verifier) = _deployBeacon(INITIAL_INDEX);

        Modules memory modules = Modules({
            beacon: beacon,
            fees: IFees(address(fees)),
            funding: IFunding(address(funding)),
            marginRatios: IMarginRatios(address(marginRatios)),
            priceImpact: IPriceImpact(address(priceImpact)),
            pricing: IPricing(address(pricing))
        });
        WithdrawalConfig memory withdrawalConfig =
            WithdrawalConfig({capacity: 20_000e6, refillPerSecond: 50e6, challengeWindow: 1 hours});
        perp = Perp(
            perpFactory.createPerp(
                FEE_RECIPIENT, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, withdrawalConfig
            )
        );
        controller = WithdrawalController(perp.withdrawalController());
        guardian = FEE_RECIPIENT;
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

        initialNextPosId = perp.nextPosId();
        initialPerpUsdc = SafeTransferLib.balanceOf(USDC, address(perp));
    }

    function _deriveAddr(string memory name) internal returns (address derived) {
        derived = hevm.addr(uint256(keccak256(abi.encodePacked(name))));
        hevm.label(derived, name);
    }

    function _etchWithConstructor(string memory what, bytes memory args, address where) internal {
        bytes memory creationCode = hevm.getCode(what);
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
}
