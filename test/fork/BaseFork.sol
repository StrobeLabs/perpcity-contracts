// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { ARBITRUM_POOL_MANAGER, ARBITRUM_USDC } from "src/config/ExternalAddresses.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IPerpFactory } from "src/interfaces/IPerpFactory.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import { IFees } from "src/interfaces/modules/IFees.sol";
import { IFunding } from "src/interfaces/modules/IFunding.sol";
import { IMarginRatios } from "src/interfaces/modules/IMarginRatios.sol";
import { IPriceImpact } from "src/interfaces/modules/IPriceImpact.sol";
import { IPricing } from "src/interfaces/modules/IPricing.sol";
import { Q96, TICK_SPACING } from "src/libraries/Constants.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    Maker,
    Modules,
    OpenInterest,
    OpenMakerParams,
    OpenTakerParams,
    Position,
    Taker
} from "src/libraries/Structs.sol";

import { Base } from "../Base.sol";
import { ConfigurableBeacon } from "../mocks/Beacon.sol";

/// @notice Exercises an isolated market created by the deployed v1.0.0 factory on Arbitrum One.
/// @dev Run with `just test-fork`; ARBITRUM_RPC_URL must serve the pinned historical state.
abstract contract BaseFork is Base {
    using FixedPointMathLib for uint256;

    // The final successful transaction of the v1.0.0 Arbitrum One Perps broadcast deployed the guard hook.
    uint256 internal constant FORK_BLOCK = 523_101_922;
    address internal constant STROBE_SAFE = 0x2D0be18386297d833E63d0B1F6bc93F391aF6F93;
    uint128 internal constant SEED_MARGIN = 20_000e6;
    uint128 internal constant RISK_TAKER_MARGIN = 6.25e6;

    struct PositionState {
        address owner;
        uint256 wallet;
        uint256 custody;
        int256 size;
    }

    IPerp internal market;

    function setUp() public virtual override {
        vm.skip(!vm.envOr("RUN_FORK_TESTS", false), "set RUN_FORK_TESTS=true to run Arbitrum fork tests");
        vm.createSelectFork(vm.envString("ARBITRUM_RPC_URL"), FORK_BLOCK);
        vm.warp(vm.getBlockTimestamp() + 1);

        // Arbitrum One v1.0.0 addresses from the perpcity-deployments README.
        perpFactory = IPerpFactory(0x1c4ad3b988d5643dE581d078abf515E77c185E18);
        address implementation = 0x173d6aEBdE31F2a330bdEB9a90E6cAcDea193b88;

        modules = Modules({
            beacon: ConfigurableBeacon(address(0)),
            fees: IFees(0xf077cf5454EE60e97618786Fc0630f043e3d97C2),
            funding: IFunding(0x9DFA23191e918d4ea72407c42bfA581Dd1E63436),
            marginRatios: IMarginRatios(0x04CB11575E290C482aFfbfD6b651Fd23bc54CA73),
            priceImpact: IPriceImpact(0x905C819466DE72891a7a9A9Bd6869D847DbE1204),
            pricing: IPricing(0xA5238656Fee3c948c6CbcA4FF0628e4767dFa29d)
        });

        createUsers();
        fundUsers(ARBITRUM_USDC);
        vm.label(implementation, "PerpImplementation");
    }

    function createForkMarket(uint256 index) internal {
        modules.beacon = new ConfigurableBeacon(index, vm.getBlockTimestamp());
        market = createPerp(modules, openWithdrawalConfig(), ARBITRUM_POOL_MANAGER, ARBITRUM_USDC, STROBE_SAFE);
        controller = IWithdrawalController(market.withdrawalController());
        labelContracts(market, ARBITRUM_POOL_MANAGER, ARBITRUM_USDC);
    }

    function forkDeadline() internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp() + EXPIRE_AFTER);
    }

    function forkUsdcBalance(address account) internal view returns (uint256) {
        return SafeTransferLib.balanceOf(ARBITRUM_USDC, account);
    }

    function assertForkCustody(uint256 actual, uint256 expected) internal view {
        assertEq(actual, expected, "market USDC custody");
        assertEq(market.accountedTvl(), expected, "accounted TVL");
    }

    function forkPositionState(uint256 id, address payer, bool isMaker) internal view returns (PositionState memory) {
        return PositionState({
            owner: market.positionOwner(id),
            wallet: forkUsdcBalance(payer),
            custody: forkUsdcBalance(address(market)),
            size: isMaker ? int256(uint256(market.makerDetails(id).liquidity)) : market.positions(id).delta.amount0()
        });
    }

    function expectForkDeposit(
        PositionState memory expected,
        address holder,
        uint256 amount,
        int256 size
    )
        internal
        pure
    {
        expected.owner = holder;
        expected.wallet -= amount;
        expected.custody += amount;
        expected.size = size;
    }

    function assertForkPositionState(PositionState memory actual, PositionState memory expected) internal view {
        assertEq(actual.owner, expected.owner, "position owner");
        assertEq(actual.wallet, expected.wallet, "payer USDC balance");
        assertEq(actual.size, expected.size, "position size");
        assertForkCustody(actual.custody, expected.custody);
    }

    function forkOpenInterest(uint128 amount, bool isLong) internal pure returns (OpenInterest memory) {
        return isLong ? OpenInterest(amount, 0) : OpenInterest(0, amount);
    }

    function openForkMaker(address holder, uint128 margin, uint128 liquidity) internal returns (uint256) {
        return openForkMaker(makerParams(holder, margin, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, liquidity));
    }

    function seedForkLiquidity() internal returns (uint256) {
        return openForkMaker(centeredMakerParams(users.maker2, SEED_MARGIN, SEED_MARGIN / 2, 2100));
    }

    function centeredMakerParams(
        address holder,
        uint128 margin,
        uint128 inventoryBudget,
        int24 halfWidth
    )
        internal
        view
        returns (OpenMakerParams memory params)
    {
        (int24 tick, uint160 sqrtPrice, uint256 price,) = market.poolState();
        // Floor to a usable tick even for markets whose index is below one.
        int24 center = tick / TICK_SPACING * TICK_SPACING;
        if (center > tick) center -= TICK_SPACING;
        params = makerParams(holder, margin, center - halfWidth, center + halfWidth, 0);
        uint256 quoteBudget = inventoryBudget / 2;
        params.liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(params.tickLower),
            TickMath.getSqrtPriceAtTick(params.tickUpper),
            quoteBudget.fullMulDiv(Q96, price),
            quoteBudget
        );
    }

    function openForkMaker(OpenMakerParams memory params) internal returns (uint256) {
        params.deadline = forkDeadline();
        return openMaker(market, params);
    }

    function openForkTaker(address holder, uint128 margin, int256 perpDelta) internal returns (uint256) {
        OpenTakerParams memory params =
            takerParams(holder, margin, perpDelta, boundUSwapFeeAtIndex(perpDelta, market.rates().lastMark) + 4);
        params.deadline = forkDeadline();
        return openTaker(market, params);
    }

    function adjustForkMaker(address holder, uint256 posId, int128 marginDelta, int128 liquidityDelta) internal {
        AdjustMakerParams memory params = adjustMakerParams(posId, marginDelta, liquidityDelta);
        params.deadline = forkDeadline();
        vm.prank(holder);
        market.adjustMaker(params);
    }

    function adjustForkTaker(
        address holder,
        uint256 posId,
        int128 marginDelta,
        int256 perpDelta,
        bool reduceOnly
    )
        internal
    {
        AdjustTakerParams memory params = adjustTakerParams(posId, marginDelta, perpDelta, reduceOnly);
        // Each of the four swap-fee components rounds up, including when closing a converted maker's dust.
        params.maxTotalFee = boundUSwapFeeAtIndex(perpDelta, market.rates().lastMark) + 4;
        params.deadline = forkDeadline();
        vm.prank(holder);
        market.adjustTaker(params);
    }

    /// @dev The oracle is the test boundary. The deployed market handles accrual and pricing for each observation.
    function moveForkIndex(uint256 index, uint256 elapsed) internal {
        uint256 publishedAt = vm.getBlockTimestamp() + elapsed;
        vm.warp(publishedAt);
        ConfigurableBeacon(address(modules.beacon)).set(index, publishedAt);
        market.touch();
    }

    function assertForkClosed(uint256 posId) internal view {
        Position memory emptyPosition;
        Maker memory emptyMaker;
        Taker memory emptyTaker;
        assertEq(market.positionOwner(posId), address(0), "position has exited");
        assertEq(market.positions(posId), emptyPosition);
        assertEq(market.makerDetails(posId), emptyMaker);
        assertEq(market.takerDetails(posId), emptyTaker);
    }
}
