// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import { IVerifier } from "@strobe/beacons/src/interfaces/IVerifier.sol";
import { ECDSAVerifier } from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { BalanceDelta, toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { Ownable } from "solady/src/auth/Ownable.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import { IAccountingToken } from "src/interfaces/IAccountingToken.sol";
import { IModuleRegistry } from "src/interfaces/IModuleRegistry.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IPerpFactory } from "src/interfaces/IPerpFactory.sol";
import { IProtocolFeeManager } from "src/interfaces/IProtocolFeeManager.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import { IFees } from "src/interfaces/modules/IFees.sol";
import { IFunding } from "src/interfaces/modules/IFunding.sol";
import { IMarginRatios } from "src/interfaces/modules/IMarginRatios.sol";
import { IPriceImpact } from "src/interfaces/modules/IPriceImpact.sol";
import { IPricing } from "src/interfaces/modules/IPricing.sol";
import { E6, POOL_MANAGER, USDC, WAD } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    Capacity,
    Maker,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    PhysicalCapacity,
    WithdrawalConfig
} from "src/libraries/Structs.sol";
import { ModuleRegistry } from "src/ModuleRegistry.sol";
import { Fees } from "src/modules/Fees.sol";
import { Funding } from "src/modules/Funding.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Pricing } from "src/modules/Pricing.sol";
import { ProtocolFeeManager } from "src/ProtocolFeeManager.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { FixedBeacon } from "./mocks/Beacon.sol";
import { FlatFees } from "./mocks/Fees.sol";
import { IPerpMock } from "./mocks/IPerpMock.sol";
import { SettableMarginRatios } from "./mocks/MarginRatios.sol";
import { WidePriceImpact } from "./mocks/PriceImpact.sol";
import { Assertions } from "./utils/Assertions.sol";
import { Defaults } from "./utils/Defaults.sol";
import { ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE } from "./mocks/PoolManagerBytecode.sol";
// Compiles the token artifact loaded by deployCodeTo.
import { TestnetUSDC } from "./utils/TestnetUSDC.sol"; // solhint-disable-line no-unused-import
import { PosIds } from "./utils/Types.sol";
import { UtilizationReference } from "./utils/UtilizationReference.sol";

/// @notice Shared fixture for the unit and fuzz tests: deploys the protocol with the default modules, creates the
/// users with initial USDC balances, and creates the default market. Markets run `PerpMock`, which adds state
/// getters, setters and library wrappers to `Perp`. The fixture uses `deployCode` to deploy IR-compiled artifacts,
/// so test suites can compile without `via_ir`.
abstract contract Base is Defaults, Assertions {
    using FixedPointMathLib for *;
    using SafeCastLib for *;
    using SafeTransferLib for address;

    /*//////////////////////////////////////////////////////////////////////////
                                     VARIABLES
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Markets created through `createPerp`; keeps their salts unique.
    uint256 internal perpCount;
    PosIds internal posIds;

    /*//////////////////////////////////////////////////////////////////////////
                                   TEST CONTRACTS
    //////////////////////////////////////////////////////////////////////////*/

    IAccountingToken internal accountingTokenImpl;
    IVerifier internal ecdsaVerifier;
    IModuleRegistry internal moduleRegistry;
    /// @dev The default market, created with `modules`.
    IPerpMock internal perp;
    IPerpFactory internal perpFactory;
    IProtocolFeeManager internal protocolFeeManager;
    /// @dev The governor of every market `createPerp` creates.
    TimelockController internal governor;
    /// @dev The default market's withdrawal controller: the factory's clone of `withdrawalControllerImpl`.
    IWithdrawalController internal controller;
    /// @dev The implementation the factory clones into every market's withdrawal controller.
    IWithdrawalController internal withdrawalControllerImpl;

    // default modules
    IFees internal fees;
    IFunding internal funding;
    IMarginRatios internal marginRatios;
    IPriceImpact internal priceImpact;
    IPricing internal pricing;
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
        // the market governor: a timelock with `users.owner` as its only proposer and an open executor
        address[] memory proposers = new address[](1);
        proposers[0] = users.owner;
        governor = new TimelockController(TIMELOCK_DELAY, proposers, new address[](1), address(0));
        withdrawalControllerImpl = new WithdrawalController();
        perpFactory = IPerpFactory(
            deployCode(
                "PerpFactory.sol",
                abi.encode(
                    accountingTokenImpl,
                    protocolFeeManager,
                    TEST_PERP_GUARD_HOOK,
                    withdrawalControllerImpl,
                    deployPerpImplementation()
                )
            )
        );
        deployCodeTo("PerpGuardHook.sol", abi.encode(address(perpFactory)), TEST_PERP_GUARD_HOOK);

        fundUsers();

        // set protocol fee
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(PROTOCOL_FEE);

        // deploy default modules
        pricing = new Pricing(users.owner, MAX_PREMIUM_RATIO);
        funding = new Funding(users.owner, WAD, WAD);
        fees = new Fees(
            users.owner,
            C_FEE,
            INS_FEE,
            Fees.LpFeeConfig(LP_FEE, LP_FEE, 1, 0, uint24(E6)),
            TARGET_UTILIZATION,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_UTIL_SLOPE,
            LIQ_FEE
        );
        marginRatios = new MarginRatios(users.owner, TIMELOCK_DELAY, defaultMakerRatios(), defaultTakerRatios());
        priceImpact = new PriceImpact(users.owner, PRICE_IMPACT_BOUND);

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
        controller = IWithdrawalController(perp.withdrawalController());

        labelContracts();
    }

    /// @dev Returns the implementation the factory uses for each market. Benchmarks override this to use `Perp`.
    function deployPerpImplementation() internal virtual returns (address) {
        return deployCode("PerpMock.sol");
    }

    /// @dev Names the shared contracts in traces. Markets created later are labeled by `createPerp`.
    function labelContracts() internal {
        labelContracts(perp, POOL_MANAGER, USDC);
        vm.label(address(accountingTokenImpl), "AccountingTokenImpl");
        vm.label(address(moduleRegistry), "ModuleRegistry");
        vm.label(address(protocolFeeManager), "ProtocolFeeManager");
        vm.label(address(withdrawalControllerImpl), "WithdrawalControllerImpl");
        vm.label(address(ecdsaVerifier), "ECDSAVerifier");
    }

    /// @dev Labels the contracts shared by local and fork markets using the selected chain's addresses.
    function labelContracts(IPerp market, IPoolManager poolManager, address collateral) internal {
        vm.label(address(poolManager), "PoolManager");
        vm.label(collateral, "USDC");
        vm.label(address(market.hooks()), "PerpGuardHook");
        vm.label(market.governor(), "Governor");
        vm.label(address(perpFactory), "PerpFactory");
        vm.label(address(modules.beacon), "Beacon");
        vm.label(address(modules.fees), "Fees");
        vm.label(address(modules.funding), "Funding");
        vm.label(address(modules.marginRatios), "MarginRatios");
        vm.label(address(modules.priceImpact), "PriceImpact");
        vm.label(address(modules.pricing), "Pricing");
        vm.label(address(market), "Perp");
        vm.label(address(controller), "WithdrawalController");
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       USERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Lets each user spend their USDC on a newly created market.
    function approveUsers(IPerp _perp) internal {
        approveUsers(_perp, USDC);
    }

    function approveUsers(IPerp _perp, address collateral) internal {
        for (uint256 i; i < allUsers.length; ++i) {
            vm.prank(allUsers[i]);
            collateral.safeApprove(address(_perp), type(uint128).max);
        }
    }

    function fundUsers() internal {
        fundUsers(USDC);
    }

    function fundUsers(address collateral) internal {
        for (uint256 i; i < allUsers.length; ++i) {
            deal(collateral, allUsers[i], INITIAL_USDC_BALANCE);
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      MARKETS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Creates a market owned by `users.perpOwner` with the open withdrawal config. See `createPerp` below.
    function createPerp(Modules memory modules_) internal returns (IPerpMock) {
        return createPerp(modules_, openWithdrawalConfig());
    }

    /// @dev Creates a market owned by `users.perpOwner` and governed by `governor`, with the default EMA
    /// window and latency, and lets it spend the USDC of every user.
    function createPerp(Modules memory modules_, WithdrawalConfig memory withdrawalConfig)
        internal
        returns (IPerpMock)
    {
        return IPerpMock(address(createPerp(modules_, withdrawalConfig, POOL_MANAGER, USDC, address(governor))));
    }

    /// @dev Creates and approves a market using the selected chain's pool manager, collateral and governor.
    function createPerp(
        Modules memory modules_,
        WithdrawalConfig memory withdrawalConfig,
        IPoolManager poolManager,
        address collateral,
        address marketGovernor
    )
        internal
        returns (IPerp newPerp)
    {
        newPerp = IPerp(
            perpFactory.createPerp(
                users.perpOwner, marketGovernor, modules_, EMA_WINDOW, LATENCY, bytes32(++perpCount), withdrawalConfig
            )
        );
        (,, uint24 nativeProtocolFee, uint24 nativeLpFee) = StateLibrary.getSlot0(poolManager, newPerp.poolId());
        assertEq(nativeProtocolFee, 0, "native directional protocol fees must remain disabled");
        assertEq(nativeLpFee, 0, "Perp fees are accounted separately from native LP fees");
        vm.label(address(newPerp), string.concat("Perp", vm.toString(perpCount)));
        approveUsers(newPerp, collateral);
    }

    /// @dev Creates a market with the default modules except flat fees charging `liqFee` on liquidations.
    function createPerpWithLiqFee(uint24 liqFee) internal returns (IPerpMock) {
        Modules memory m = modules;
        m.fees = new FlatFees(C_FEE, INS_FEE, LP_FEE, 0.01e18, 0.01e18, liqFee);
        return createPerp(m);
    }

    /// @dev Creates a market with the default modules except a price-impact band that never binds.
    function createWidePerp() internal returns (IPerpMock) {
        Modules memory m = modules;
        m.priceImpact = new WidePriceImpact();
        return createPerp(m);
    }

    /// @dev Creates a market with a 5% creator fee and opens the four default positions on it. Funding then drains
    /// the long into bad debt, and the long is fully liquidated. Returns the surviving short and the total swap fee.
    function createHighFeePerpWithBadDebt()
        internal
        returns (IPerpMock highFeePerp, uint256 shortPosId, uint24 totalSwapFee)
    {
        totalSwapFee = HIGH_CREATOR_FEE + INS_FEE + LP_FEE + PROTOCOL_FEE;
        Modules memory m = modules;
        m.fees = new FlatFees(HIGH_CREATOR_FEE, INS_FEE, LP_FEE, 0.01e18, 0.01e18, LIQ_FEE);
        OpenTakerParams memory longParams = taker1Params();
        longParams.maxTotalFee = boundUSwapFeeAtIndex(longParams.perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee);
        OpenTakerParams memory shortParams = taker2Params();
        shortParams.maxTotalFee = boundUSwapFeeAtIndex(shortParams.perpDelta, MAX_DEFAULT_SWAP_INDEX, totalSwapFee);
        highFeePerp = createPerp(m);

        openMaker(highFeePerp, maker1Params());
        openMaker(highFeePerp, maker2Params());
        uint256 longPosId = openTaker(highFeePerp, longParams);
        shortPosId = openTaker(highFeePerp, shortParams);

        moveIndexAndSettle(highFeePerp, INITIAL_INDEX * 17 / 20, 4 days);

        uint128 longAmount = fullTakerAmount(highFeePerp, longPosId);
        vm.prank(users.liquidator);
        highFeePerp.liquidateTaker(longPosId, users.liquidationFeeRecipient, longAmount);
    }

    /// @dev Default modules with production pricing, price impact, funding and fees, and settable ratios with taker
    /// ratios 10/7/4%.
    function productionModules(
        uint256 maxPremiumRatio,
        uint256 priceImpactBound
    )
        internal
        returns (Modules memory m, SettableMarginRatios ratios)
    {
        m = modules;
        ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.1e6, 0.07e6, 0.04e6);
        m.marginRatios = ratios;
        m.pricing = new Pricing(users.owner, maxPremiumRatio);
        m.priceImpact = new PriceImpact(users.owner, priceImpactBound);
        m.funding = new Funding(users.owner, MAX_FUNDING_PER_DAY_PERCENT, FUNDING_RATE_MULTIPLIER);
        m.fees = deployProductionFees();
    }

    /// @dev Swaps the default market's margin-ratio module for a `SettableMarginRatios` with the default ratios.
    function installSettableMarginRatios() internal returns (SettableMarginRatios ratios) {
        ratios = new SettableMarginRatios();
        vm.prank(address(governor));
        perp.setMarginRatiosModule(ratios);
    }

    /// @dev Sets the index of the default FixedBeacon, which every market created from `modules` reads.
    function updateBeacon(uint256 index) internal {
        FixedBeacon(address(modules.beacon)).setIndex(index);
    }

    /// @dev Sets the index, then touches `_perp` now, an hour later, and `settleTime` after that, so its mark, EMAs,
    /// and funding follow the move.
    function moveIndexAndSettle(IPerp _perp, uint256 index, uint256 settleTime) internal {
        updateBeacon(index);
        _perp.touch();
        skip(1 hours);
        _perp.touch();
        skip(settleTime);
        _perp.touch();
    }

    /// @dev Moves the index 1% and settles the default market, so funding and both utilization cumulatives are nonzero.
    function settleNonzeroAccrualHistory() internal {
        moveIndexAndSettle(perp, INITIAL_INDEX * 101 / 100, 1 hours);
        assertNotEq(perp.cumulatives().fundingX96, 0, "funding history");
        assertGt(perp.cumulatives().longUtilPaymentsX96, 0, "long utilization history");
        assertGt(perp.cumulatives().shortUtilPaymentsX96, 0, "short utilization history");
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

    /// @dev Opens as the funded holder.
    function openMaker(IPerp _perp, OpenMakerParams memory params) internal returns (uint256 posId) {
        vm.prank(params.holder);
        posId = _perp.openMaker(params);
    }

    function openTaker(OpenTakerParams memory params) internal returns (uint256) {
        return openTaker(perp, params);
    }

    /// @dev Opens as the funded holder.
    function openTaker(IPerp _perp, OpenTakerParams memory params) internal returns (uint256 posId) {
        vm.prank(params.holder);
        posId = _perp.openTaker(params);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      GETTERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Absolute perp exposure of a taker position on the default market.
    function fullTakerAmount(uint256 posId) internal view returns (uint128) {
        return fullTakerAmount(perp, posId);
    }

    /// @dev Absolute perp exposure of a taker position.
    function fullTakerAmount(IPerp _perp, uint256 posId) internal view returns (uint128) {
        return int256(_perp.positions(posId).delta.amount0()).abs().toUint128();
    }

    function makerCapacity(IPerp _perp, Maker memory maker) internal view returns (Capacity memory) {
        (, uint160 price,,) = _perp.poolState();
        (uint256 longX64, uint256 shortX64) = UtilizationReference.capacityX64(maker, price, _perp.utilizationBand());
        return Capacity(uint128(longX64 >> 64), uint128(shortX64 >> 64));
    }

    /// @dev The ERC-1967 implementation a proxy points to.
    function implementationOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   LIQUIDITY MATH
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The perp (amount0) and USD (amount1) principal V4 moves for `liquidity` over [`tickLower`, `tickUpper`]
    /// at `sqrtPrice`, rounded up as when liquidity is added or down as when it is removed.
    function principalAmounts(
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint160 sqrtPrice,
        bool roundUp
    )
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        (uint160 sqrtLower, uint160 sqrtInRange, uint160 sqrtUpper) = _sqrtRange(tickLower, tickUpper, sqrtPrice);
        amount0 = SqrtPriceMath.getAmount0Delta(sqrtInRange, sqrtUpper, liquidity, roundUp);
        amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtInRange, liquidity, roundUp);
    }

    /// @dev The balance delta of adding `liquidity`: the principal paid into the pool, rounded up.
    function addLiquidityDelta(
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint160 sqrtPrice
    )
        internal
        pure
        returns (BalanceDelta)
    {
        (uint256 amount0, uint256 amount1) = principalAmounts(tickLower, tickUpper, liquidity, sqrtPrice, true);
        return toBalanceDelta(-amount0.toInt128(), -amount1.toInt128());
    }

    /// @dev The balance delta of removing `liquidity`: the principal paid out of the pool, rounded down.
    function removeLiquidityDelta(
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint160 sqrtPrice
    )
        internal
        pure
        returns (BalanceDelta)
    {
        (uint256 amount0, uint256 amount1) = principalAmounts(tickLower, tickUpper, liquidity, sqrtPrice, false);
        return toBalanceDelta(amount0.toInt128(), amount1.toInt128());
    }

    /// @dev The close capacity `liquidity` over [`tickLower`, `tickUpper`] backs at `sqrtPrice`, at X64 precision: the
    /// perps below the price absorb long closes and the perps above it absorb short closes.
    function physicalCapacityX64(
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint160 sqrtPrice
    )
        internal
        pure
        returns (PhysicalCapacity memory)
    {
        (uint160 sqrtLower, uint160 sqrtInRange, uint160 sqrtUpper) = _sqrtRange(tickLower, tickUpper, sqrtPrice);
        return PhysicalCapacity({
            longCloseX64: UtilizationReference.amount0X64(sqrtLower, sqrtInRange, liquidity),
            shortCloseX64: UtilizationReference.amount0X64(sqrtInRange, sqrtUpper, liquidity)
        });
    }

    /// @dev The range bounds and `sqrtPrice` clamped into them, as V4 splits a range's principal.
    function _sqrtRange(
        int24 tickLower,
        int24 tickUpper,
        uint160 sqrtPrice
    )
        private
        pure
        returns (uint160 sqrtLower, uint160 sqrtInRange, uint160 sqrtUpper)
    {
        sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
        sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);
        sqrtInRange = sqrtPrice < sqrtLower ? sqrtLower : sqrtPrice > sqrtUpper ? sqrtUpper : sqrtPrice;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                        LOGS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Expects the next call not to emit `PositionOwnerUpdated` from `_perp`.
    function expectNoOwnerUpdate(IPerp _perp) internal {
        vm.expectEmit(false, false, false, false, address(_perp), 0);
        emit IPerp.PositionOwnerUpdated(0, address(0), address(0));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  REVERT ASSERTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Asserts that an owner-only call on the default market reverts for a stranger and for the governor.
    function expectRevert_NotOwner(bytes memory callData) internal {
        bytes memory revertData = abi.encodeWithSelector(Ownable.Unauthorized.selector);
        _expectRevertFrom(perp, users.attacker, callData, revertData);
        _expectRevertFrom(perp, address(governor), callData, revertData);
    }

    /// @dev Asserts that a governor-only call on the default market reverts for a stranger and for the owner.
    function expectRevert_NotGovernor(bytes memory callData) internal {
        bytes memory revertData = abi.encodeWithSelector(Errors.NotGovernor.selector);
        _expectRevertFrom(perp, users.attacker, callData, revertData);
        _expectRevertFrom(perp, users.perpOwner, callData, revertData);
    }

    /// @dev Asserts that a call with an expired deadline fails with the exact error on the default market.
    function expectRevert_DeadlineExpired(address caller, bytes memory callData) internal {
        _expectRevertFrom(perp, caller, callData, abi.encodeWithSelector(Errors.DeadlineExpired.selector));
    }

    /// @dev Asserts that a call with a margin input above int128.max fails with MarginTooHigh on the default market.
    function expectRevert_MarginTooHigh(address caller, bytes memory callData) internal {
        _expectRevertFrom(perp, caller, callData, abi.encodeWithSelector(Errors.MarginTooHigh.selector));
    }

    /// @dev Asserts that a maker-only call on a taker position fails with NonMakerPosition on the default market.
    function expectRevert_NonMakerPosition(address caller, bytes memory callData) internal {
        _expectRevertFrom(perp, caller, callData, abi.encodeWithSelector(Errors.NonMakerPosition.selector));
    }

    /// @dev Asserts that a taker-only call on a maker position fails with NonTakerPosition on the default market.
    function expectRevert_NonTakerPosition(address caller, bytes memory callData) internal {
        _expectRevertFrom(perp, caller, callData, abi.encodeWithSelector(Errors.NonTakerPosition.selector));
    }

    /// @dev Asserts that `users.attacker` cannot execute the call on the default market.
    function expectRevert_UnauthorizedCaller(bytes memory callData) internal {
        expectRevert_UnauthorizedCaller(perp, callData);
    }

    /// @dev The same authorization assertion for another market created by a test.
    function expectRevert_UnauthorizedCaller(IPerp _perp, bytes memory callData) internal {
        _expectRevertFrom(_perp, users.attacker, callData, abi.encodeWithSelector(Errors.UnauthorizedCaller.selector));
    }

    /// @dev Asserts a call referencing a missing position fails on the default market.
    function expectRevert_PositionDoesNotExist(address caller, bytes memory callData) internal {
        _expectRevertFrom(perp, caller, callData, abi.encodeWithSelector(Errors.PositionDoesNotExist.selector));
    }

    /// @dev Calls `_perp` as `caller` and asserts it reverts with exactly `revertData`.
    function _expectRevertFrom(IPerp _perp, address caller, bytes memory callData, bytes memory revertData) private {
        vm.prank(caller);
        (bool success, bytes memory returnData) = address(_perp).call(callData);
        assertFalse(success, "call succeeded");
        assertEq(returnData, revertData, "revert data");
    }
}
