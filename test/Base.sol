// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";

import {AccountingToken} from "src/AccountingToken.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {ModuleRegistry} from "src/ModuleRegistry.sol";
import {Perp} from "src/Perp.sol";
import {PerpFactory} from "src/PerpFactory.sol";
import {ProtocolFeeManager} from "src/ProtocolFeeManager.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {E6, MAX_SQRT_PRICE_X96, MIN_SWAP_SQRT_PRICE, POOL_MANAGER, USDC, WAD} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {
    Capacity,
    Cumulatives,
    Maker,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    Position,
    SwapResult,
    Taker,
    UtilizationBand,
    WithdrawalConfig
} from "src/libraries/Structs.sol";
import {Fees} from "src/modules/Fees.sol";
import {Funding} from "src/modules/Funding.sol";
import {MarginRatios} from "src/modules/MarginRatios.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {Pricing} from "src/modules/Pricing.sol";

import {FixedBeacon} from "./mocks/Beacon.sol";
import {Defaults} from "./utils/Defaults.sol";
import {FlatFees} from "./utils/PerpTestModules.sol";
import {ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE} from "./utils/PoolManagerBytecode.sol";
// Unreferenced: compiles the artifact `deployCodeTo` loads, so filtered test runs can deploy it.
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {FeeAmts, PosIds} from "./utils/Types.sol";
import {UtilizationReference} from "./utils/UtilizationReference.sol";
import {WithdrawalGovernance} from "./utils/WithdrawalGovernance.sol";

/// @notice Shared fixture for the unit and fuzz tests: deploys the protocol with the default modules, creates the
/// users, and creates the default market.
abstract contract Base is Defaults, WithdrawalGovernance {
    using FixedPointMathLib for *;
    using SafeCastLib for *;
    using SafeTransferLib for address;

    /*//////////////////////////////////////////////////////////////////////////
                                     VARIABLES
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Every address made by `createUser`, which `approveUsers` iterates.
    address[] internal allUsers;
    /// @dev Markets created through `createPerp`; keeps their salts unique.
    uint256 internal perpCount;
    PosIds internal posIds;

    /*//////////////////////////////////////////////////////////////////////////
                                   TEST CONTRACTS
    //////////////////////////////////////////////////////////////////////////*/

    AccountingToken internal accountingTokenImpl;
    ECDSAVerifier internal ecdsaVerifier;
    ModuleRegistry internal moduleRegistry;
    /// @dev The default market, created with `modules`.
    Perp internal perp;
    PerpFactory internal perpFactory;
    ProtocolFeeManager internal protocolFeeManager;

    // default modules
    Fees internal fees;
    Funding internal funding;
    MarginRatios internal marginRatios;
    PriceImpact internal priceImpact;
    Pricing internal pricing;
    Modules internal modules;

    /*//////////////////////////////////////////////////////////////////////////
                                       SET-UP
    //////////////////////////////////////////////////////////////////////////*/

    function setUp() public virtual {
        createUsers();

        // deploy pool manager and testnet usdc to their configured addresses
        vm.etch(address(POOL_MANAGER), ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE);
        deployCodeTo("TestnetUSDC.sol", abi.encode(users.owner), USDC);

        // deploy core contracts
        moduleRegistry = new ModuleRegistry(users.owner);
        accountingTokenImpl = new AccountingToken();
        protocolFeeManager = new ProtocolFeeManager(users.owner);
        marketGovernor = deployControllerTimelock(users.owner);
        perpFactory = new PerpFactory(
            address(accountingTokenImpl),
            protocolFeeManager,
            TEST_PERP_GUARD_HOOK,
            address(new WithdrawalController()),
            address(new Perp())
        );
        deployCodeTo("PerpGuardHook.sol", abi.encode(address(perpFactory)), TEST_PERP_GUARD_HOOK);

        // set protocol fee
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(PROTOCOL_FEE);

        // deploy default modules
        pricing = new Pricing(users.owner, 0.1e18);
        funding = new Funding(users.owner, WAD, WAD);
        fees = new Fees(
            users.owner,
            0.0001e6,
            0.001e6,
            Fees.LpFeeConfig(0.01e6, 0.01e6, 1, 0, 1e6),
            0.8e18,
            0.01e18,
            0.01e18,
            0.01e6
        );
        marginRatios = new MarginRatios(
            users.owner,
            uint48(TIMELOCK_DELAY),
            MarginRatios.Ratios(1e6, 0.9e6, 0.8e6),
            MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
        priceImpact = new PriceImpact(users.owner, 0.1e18);

        // deploy beacon verifier and default beacon
        ecdsaVerifier = new ECDSAVerifier(users.owner, users.owner);
        modules = Modules({
            beacon: new FixedBeacon(INITIAL_INDEX),
            fees: fees,
            funding: funding,
            marginRatios: marginRatios,
            priceImpact: priceImpact,
            pricing: pricing
        });

        // create default market
        perp = createPerp(modules);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       USERS
    //////////////////////////////////////////////////////////////////////////*/

    function createUsers() internal {
        users.attacker = createUser("attacker");
        users.backstopper = createUser("backstopper");
        users.donor = createUser("donor");
        users.feeRecipient = createUser("feeRecipient");
        users.liquidationFeeRecipient = createUser("liquidationFeeRecipient");
        users.liquidator = createUser("liquidator");
        users.maker1 = createUser("maker1");
        users.maker2 = createUser("maker2");
        users.owner = createUser("owner");
        users.perpOwner = createUser("perpOwner");
        users.positionRecipient = createUser("positionRecipient");
        users.taker1 = createUser("taker1");
        users.taker2 = createUser("taker2");
    }

    /// @dev Creates a labeled address that every market created afterwards through `createPerp` may spend USDC from.
    function createUser(string memory name) internal returns (address user) {
        user = makeAddr(name);
        allUsers.push(user);
    }

    /// @dev Lets `market` spend the USDC of every user.
    function approveUsers(Perp market) internal {
        for (uint256 i; i < allUsers.length; ++i) {
            vm.prank(allUsers[i]);
            USDC.safeApprove(address(market), type(uint128).max);
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      MARKETS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Creates a market owned by `users.perpOwner` with the open withdrawal config. See `createPerp` below.
    function createPerp(Modules memory modules_) internal returns (Perp) {
        return createPerp(modules_, openWithdrawalConfig());
    }

    /// @dev Creates a market owned by `users.perpOwner` and governed by `marketGovernor`, with the default EMA
    /// window and latency, and lets it spend the USDC of every user.
    function createPerp(Modules memory modules_, WithdrawalConfig memory withdrawalConfig)
        internal
        returns (Perp market)
    {
        market = Perp(
            perpFactory.createPerp(
                users.perpOwner,
                address(marketGovernor),
                modules_,
                EMA_WINDOW,
                LATENCY,
                bytes32(++perpCount),
                withdrawalConfig
            )
        );
        approveUsers(market);
    }

    /// @dev Creates a market with the default modules except flat fees charging `liqFee` on liquidations.
    function createPerpWithLiqFee(uint24 liqFee) internal returns (Perp) {
        Modules memory m = modules;
        m.fees = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, liqFee);
        return createPerp(m);
    }

    /// @dev Creates a market with a 5% creator fee and opens the four default positions on it. Funding then drains
    /// the long into bad debt, and the long is fully liquidated. Returns the surviving short and the total swap fee.
    function createHighFeePerpWithBadDebt() internal returns (Perp market, uint256 shortPosId, uint24 totalSwapFee) {
        totalSwapFee = 0.05e6 + 0.001e6 + 0.01e6 + PROTOCOL_FEE;
        Modules memory m = modules;
        m.fees = new FlatFees(0.05e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 0.01e6);
        OpenTakerParams memory longParams = taker1Params();
        longParams.maxTotalFee = boundUSwapFeeAtIndex(longParams.perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee);
        OpenTakerParams memory shortParams = taker2Params();
        shortParams.maxTotalFee = boundUSwapFeeAtIndex(shortParams.perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee);
        market = createPerp(m);

        openMaker(market, maker1Params());
        openMaker(market, maker2Params());
        uint256 longPosId = openTaker(market, longParams);
        shortPosId = openTaker(market, shortParams);

        moveIndexAndSettle(market, INITIAL_INDEX * 17 / 20, 4 days);

        uint128 longAmount = fullTakerAmount(market, longPosId);
        vm.prank(users.liquidator);
        market.liquidateTaker(longPosId, users.liquidationFeeRecipient, longAmount);
    }

    /// @dev Sets the index of the default FixedBeacon, which every market created from `modules` reads.
    function updateBeacon(uint256 index) internal {
        FixedBeacon(address(modules.beacon)).setIndex(index);
    }

    /// @dev Sets the index, then touches `market` now, an hour later, and `settleTime` after that, so its mark, EMAs,
    /// and funding follow the move.
    function moveIndexAndSettle(Perp market, uint256 index, uint256 settleTime) internal {
        updateBeacon(index);
        market.touch();
        skip(1 hours);
        market.touch();
        skip(settleTime);
        market.touch();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     POSITIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Opens the default maker 1 position on the default market and records its id.
    function openMaker1() internal {
        posIds.maker1 = openMaker(maker1Params());
    }

    /// @dev Opens the default maker 2 position on the default market and records its id.
    function openMaker2() internal {
        posIds.maker2 = openMaker(maker2Params());
    }

    /// @dev Opens the default taker 1 position on the default market and records its id.
    function openTaker1() internal {
        posIds.taker1 = openTaker(taker1Params());
    }

    /// @dev Opens the default taker 2 position on the default market and records its id.
    function openTaker2() internal {
        posIds.taker2 = openTaker(taker2Params());
    }

    function openMaker(OpenMakerParams memory params) internal returns (uint256) {
        return openMaker(perp, params);
    }

    /// @dev Tops up the holder's USDC by the margin and opens the position as the holder.
    function openMaker(Perp market, OpenMakerParams memory params) internal returns (uint256 posId) {
        deal(USDC, params.holder, USDC.balanceOf(params.holder) + params.margin);
        vm.prank(params.holder);
        posId = market.openMaker(params);
    }

    function openTaker(OpenTakerParams memory params) internal returns (uint256) {
        return openTaker(perp, params);
    }

    /// @dev Tops up the holder's USDC by the margin and opens the position as the holder.
    function openTaker(Perp market, OpenTakerParams memory params) internal returns (uint256 posId) {
        deal(USDC, params.holder, USDC.balanceOf(params.holder) + params.margin);
        vm.prank(params.holder);
        posId = market.openTaker(params);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      GETTERS
    //////////////////////////////////////////////////////////////////////////*/

    function position(Perp market, uint256 posId) internal view returns (Position memory) {
        return market.positions(posId);
    }

    function makerDetails(Perp market, uint256 posId) internal view returns (Maker memory) {
        return market.makerDetails(posId);
    }

    function takerDetails(Perp market, uint256 posId) internal view returns (Taker memory) {
        return market.takerDetails(posId);
    }

    function cumulatives(Perp market) internal view returns (Cumulatives memory) {
        return market.cumulatives();
    }

    /// @dev Absolute perp exposure of a taker position on the default market.
    function fullTakerAmount(uint256 posId) internal view returns (uint128) {
        return fullTakerAmount(perp, posId);
    }

    /// @dev Absolute perp exposure of a taker position.
    function fullTakerAmount(Perp market, uint256 posId) internal view returns (uint128) {
        return int256(market.positions(posId).delta.amount0()).abs().toUint128();
    }

    function makerCapacity(Perp market, Maker memory maker) internal view returns (Capacity memory) {
        (, uint160 price,,) = market.poolState();
        (uint256 longX64, uint256 shortX64) = UtilizationReference.capacityX64(maker, price, market.utilizationBand());
        return Capacity(uint128(longX64 >> 64), uint128(shortX64 >> 64));
    }

    function rawCapacity(Perp market, Maker memory maker) internal view returns (Capacity memory) {
        (, uint160 price,,) = market.poolState();
        (uint256 longX64, uint256 shortX64) = UtilizationReference.capacityX64(
            maker, price, UtilizationBand(uint128(MIN_SWAP_SQRT_PRICE), uint128(MAX_SQRT_PRICE_X96))
        );
        return Capacity(uint128(shortX64 >> 64), uint128(longX64 >> 64));
    }

    function feeAmts(Position memory pos, uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
        internal
        pure
        returns (FeeAmts memory)
    {
        uint256 volume = pos.delta.amount1().abs();

        uint256 creatorFeeAmt = volume.fullMulDivUp(creatorFee, E6);
        uint256 insuranceFeeAmt = volume.fullMulDivUp(insuranceFee, E6);
        uint256 lpFeeAmt = volume.fullMulDivUp(lpFee, E6);
        uint256 protocolFeeAmt = volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint128 totalFeeAmt = (creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt).toUint128();

        return FeeAmts({
            creatorFee: creatorFeeAmt,
            insuranceFee: insuranceFeeAmt,
            lpFee: lpFeeAmt,
            protocolFee: protocolFeeAmt,
            totalFee: totalFeeAmt
        });
    }

    /// @dev The ERC-1967 implementation a proxy points to.
    function implementationOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                        LOGS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Whether the default market emitted a PositionOwnerUpdated event.
    function hasOwnerUpdate(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == IPerp.PositionOwnerUpdated.selector) {
                return true;
            }
        }
        return false;
    }

    /// @dev The liquidation fee from the first `sig` liquidation event `market` emitted.
    function liqFeeFromLogs(address market, Vm.Log[] memory logs, bytes32 sig) internal pure returns (uint256 fee) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == market && logs[i].topics[0] == sig) {
                (, fee) = abi.decode(logs[i].data, (uint128, uint256));
                return fee;
            }
        }
        revert("missing liquidation event");
    }

    /// @dev The swap result of the first TakerClosed event.
    function swapResultFromTakerClosed(Vm.Log[] memory logs) internal pure returns (SwapResult memory sr) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (, sr,,,,) = abi.decode(logs[i].data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
                return sr;
            }
        }
        revert("TakerClosed not found");
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   ACCESS CONTROL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Asserts that an owner-only call on the default market reverts for a stranger and for the governor.
    function expectRevert_NotOwner(bytes memory callData) internal {
        bytes memory revertData = abi.encodeWithSelector(Ownable.Unauthorized.selector);
        _expectRevertFrom(users.attacker, callData, revertData);
        _expectRevertFrom(address(marketGovernor), callData, revertData);
    }

    /// @dev Asserts that a governor-only call on the default market reverts for a stranger and for the owner.
    function expectRevert_NotGovernor(bytes memory callData) internal {
        bytes memory revertData = abi.encodeWithSelector(Errors.NotGovernor.selector);
        _expectRevertFrom(users.attacker, callData, revertData);
        _expectRevertFrom(users.perpOwner, callData, revertData);
    }

    /// @dev Calls the default market as `caller` and asserts it reverts with exactly `revertData`.
    function _expectRevertFrom(address caller, bytes memory callData, bytes memory revertData) private {
        vm.prank(caller);
        (bool success, bytes memory returnData) = address(perp).call(callData);
        assertFalse(success, "unauthorized call succeeded");
        assertEq(returnData, revertData, "revert data");
    }
}
