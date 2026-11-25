// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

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
import {
    AdjustMakerParams,
    AdjustTakerParams,
    Modules,
    OpenMakerParams,
    OpenTakerParams
} from "src/libraries/Structs.sol";

import { Base } from "../Base.sol";
import { FixedBeacon } from "../mocks/Beacon.sol";

/// @notice Exercises an isolated market created by the deployed v1.0.0 factory on Arbitrum One.
/// @dev Run with `just test-fork`; ARBITRUM_RPC_URL must serve the pinned historical state.
abstract contract BaseFork is Base {
    // The final successful transaction of the v1.0.0 Arbitrum One Perps broadcast deployed the guard hook.
    uint256 internal constant FORK_BLOCK = 523_101_922;
    address internal constant STROBE_SAFE = 0x2D0be18386297d833E63d0B1F6bc93F391aF6F93;
    uint128 internal constant SEED_MARGIN = 20_000e6;
    uint128 internal constant SEED_LIQUIDITY = 10e9;
    uint128 internal constant RISK_TAKER_MARGIN = 6.25e6;
    uint128 internal constant RISK_TAKER_AMOUNT = 1e6;

    IPerp internal market;

    function setUp() public override {
        vm.skip(!vm.envOr("RUN_FORK_TESTS", false), "set RUN_FORK_TESTS=true to run Arbitrum fork tests");
        vm.createSelectFork(vm.envString("ARBITRUM_RPC_URL"), FORK_BLOCK);
        vm.warp(vm.getBlockTimestamp() + 1);

        // Arbitrum One v1.0.0 addresses from the perpcity-deployments README.
        perpFactory = IPerpFactory(0x1c4ad3b988d5643dE581d078abf515E77c185E18);
        address implementation = 0x173d6aEBdE31F2a330bdEB9a90E6cAcDea193b88;

        modules = Modules({
            beacon: new FixedBeacon(INITIAL_INDEX),
            fees: IFees(0xf077cf5454EE60e97618786Fc0630f043e3d97C2),
            funding: IFunding(0x9DFA23191e918d4ea72407c42bfA581Dd1E63436),
            marginRatios: IMarginRatios(0x04CB11575E290C482aFfbfD6b651Fd23bc54CA73),
            priceImpact: IPriceImpact(0x905C819466DE72891a7a9A9Bd6869D847DbE1204),
            pricing: IPricing(0xA5238656Fee3c948c6CbcA4FF0628e4767dFa29d)
        });

        createUsers();
        fundUsers(ARBITRUM_USDC);
        market = createPerp(modules, openWithdrawalConfig(), ARBITRUM_POOL_MANAGER, ARBITRUM_USDC, STROBE_SAFE);
        controller = IWithdrawalController(market.withdrawalController());
        labelContracts(market, ARBITRUM_POOL_MANAGER, ARBITRUM_USDC);
        vm.label(implementation, "PerpImplementation");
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

    function openForkMaker(address holder, uint128 margin, uint128 liquidity) internal returns (uint256) {
        return _openForkMaker(makerParams(holder, margin, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, liquidity));
    }

    function seedForkLiquidity() internal returns (uint256) {
        return _openForkMaker(
            makerParams(users.maker2, SEED_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, SEED_LIQUIDITY)
        );
    }

    function _openForkMaker(OpenMakerParams memory params) private returns (uint256) {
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
        vm.warp(vm.getBlockTimestamp() + elapsed);
        updateBeacon(index);
        market.touch();
    }

    function openForkRiskMaker(address holder) internal returns (uint256) {
        return openForkMaker(holder, MAKER_1_MARGIN, MAKER_1_LIQUIDITY);
    }

    function openForkRiskTaker(address holder, bool isLong) internal returns (uint256) {
        // A $50 position with $6.25 collateral starts above initial margin and can cross both risk thresholds.
        int256 amount = int256(uint256(RISK_TAKER_AMOUNT));
        return openForkTaker(holder, RISK_TAKER_MARGIN, isLong ? amount : -amount);
    }

    function distressForkMaker(bool forBackstop) internal {
        // The higher mark raises the value of the maker's range while the pool stays at the starting price.
        moveForkIndex(INITIAL_INDEX * (forBackstop ? 175 : 150) / 100, 1 hours);
    }

    function distressForkTaker(bool isLong, bool forBackstop) internal {
        uint256 adverseMove = forBackstop ? 12 : 8;
        moveForkIndex(INITIAL_INDEX * (isLong ? 100 - adverseMove : 100 + adverseMove) / 100, 1 hours);
    }
}
