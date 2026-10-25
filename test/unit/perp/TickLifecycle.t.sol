// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { POOL_MANAGER, TICK_SPACING } from "src/libraries/Constants.sol";
import { AdjustMakerParams, Cumulatives, Maker, Modules, OpenMakerParams, TickInfo } from "src/libraries/Structs.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import { Base } from "../../Base.sol";
import { PerpMock } from "../../mocks/PerpMock.sol";
import { SettableFunding } from "../../mocks/Funding.sol";

/// @dev openMaker and moveMaker initialize ticks; adjustMaker, moveMaker and liquidateMaker delete them.
/// This suite owns the shared/unshared endpoint and current-tick boundary matrix.
/// Entry-point suites assert their tick events without repeating this matrix.
contract TickLifecycleTest is Base {
    /// @dev Rate of the settable funding module: nonzero, so tick funding snapshots differ from zero.
    int88 internal constant FUNDING_RATE = 1e18;

    function setUp() public override {
        super.setUp();
        _createFundedPerp();
        openTaker1();
        openTaker2();
        skip(1 days);
        perp.touch();
        assertGt(perp.cumulatives().fundingX96, 0, "funding history distinguishes initialized state from zero");
        assertGt(perp.cumulatives().lpFeeGrowthGlobalX128, 0, "fee history distinguishes initialized state from zero");
    }

    // Happy paths

    function test_openMaker_NewTicksInitializeBelowPriceAndLeaveAbovePriceAtZero() public {
        Cumulatives memory cumls = perp.cumulatives();
        vm.expectEmit(address(perp));
        emit IPerp.TickInitialized(MAKER_1_TICK_LOWER, cumls.fundingX96, cumls.fundingDivSqrtPX192);
        vm.expectEmit(address(perp));
        emit IPerp.TickInitialized(MAKER_1_TICK_UPPER, 0, 0);

        openMaker1();

        TickInfo memory lower = _tick(MAKER_1_TICK_LOWER);
        assertEq(lower.cumlFundingOppX96, cumls.fundingX96);
        assertEq(lower.cumlFundingDivSqrtPOppX192, cumls.fundingDivSqrtPX192);
        assertEq(lower.lpFeeGrowthOutsideX128, cumls.lpFeeGrowthGlobalX128);
        _assertCleared(MAKER_1_TICK_UPPER);
        _assertPoolReconciles();
    }

    function test_openMaker_ReusedTicksPreserveHistoryAndDoNotEmitInitialization() public {
        openMaker1();
        skip(1 days);
        perp.touch();
        bytes memory lowerBefore = abi.encode(_tick(MAKER_1_TICK_LOWER));
        bytes memory upperBefore = abi.encode(_tick(MAKER_1_TICK_UPPER));
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.TickInitialized(0, 0, 0);
        openMaker(maker1Params());
        assertEq(abi.encode(_tick(MAKER_1_TICK_LOWER)), lowerBefore);
        assertEq(abi.encode(_tick(MAKER_1_TICK_UPPER)), upperBefore);
        _assertPoolReconciles();
    }

    function test_adjustMaker_PreservesSharedTicksUntilLastProviderLeaves() public {
        openMaker1();
        uint256 otherId = openMaker(maker1Params());
        bytes memory lowerBefore = abi.encode(_tick(MAKER_1_TICK_LOWER));
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.TickDeleted(0);
        _remove(posIds.maker1);
        assertEq(abi.encode(_tick(MAKER_1_TICK_LOWER)), lowerBefore);
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(MAKER_1_TICK_LOWER);
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(MAKER_1_TICK_UPPER);
        _remove(otherId);
        _assertCleared(MAKER_1_TICK_LOWER);
        _assertCleared(MAKER_1_TICK_UPPER);

        skip(1 days);
        perp.touch();
        openMaker1();
        assertEq(
            _tick(MAKER_1_TICK_LOWER).cumlFundingOppX96, perp.cumulatives().fundingX96, "reinitialize at new epoch"
        );
        _assertPoolReconciles();
    }

    function test_adjustMaker_PreservesOnlySharedLowerTick() public {
        _assertOneSharedEndpoint(true);
    }

    function test_adjustMaker_PreservesOnlySharedUpperTick() public {
        _assertOneSharedEndpoint(false);
    }

    function test_openMaker_NewTickAtCurrentTickInitializesAsBelow() public {
        int24 boundary = 39_120;
        updateBeacon(indexInsideTick(boundary));
        _createFundedPerp();
        skip(1 hours);
        perp.touch();
        (int24 tick,,,) = perp.poolState();
        assertEq(tick, boundary);
        Cumulatives memory cumls = perp.cumulatives();
        assertNotEq(cumls.fundingX96, 0);
        vm.expectEmit(address(perp));
        emit IPerp.TickInitialized(boundary, cumls.fundingX96, cumls.fundingDivSqrtPX192);
        openMaker(makerParams(users.maker1, MAKER_1_MARGIN, boundary, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY));
        TickInfo memory expected = TickInfo(cumls.fundingX96, cumls.fundingDivSqrtPX192, cumls.lpFeeGrowthGlobalX128);
        assertEq(abi.encode(_tick(boundary)), abi.encode(expected));
        _assertPoolReconciles();
    }

    // Helpers

    /// @dev Replaces `perp` with a market whose funding module charges `FUNDING_RATE`, upgraded to `PerpMock`, with
    /// maker 2 open.
    function _createFundedPerp() internal {
        SettableFunding fixedFunding = new SettableFunding();
        vm.label(address(fixedFunding), "fixedFunding");
        fixedFunding.setRate(FUNDING_RATE);
        Modules memory m = modules;
        m.funding = fixedFunding;
        perp = createPerp(m);
        upgradeToPerpMock(perp);
        openMaker2();
    }

    function _assertOneSharedEndpoint(bool shareLower) internal {
        openMaker1();
        OpenMakerParams memory params = maker1Params();
        params.margin = 400e6;
        params.liquidity /= 2;
        if (shareLower) params.tickUpper = MAKER_2_TICK_UPPER;
        else params.tickLower = MAKER_2_TICK_LOWER;
        openMaker(params);
        int24 kept = shareLower ? MAKER_1_TICK_LOWER : MAKER_1_TICK_UPPER;
        int24 deleted = shareLower ? MAKER_1_TICK_UPPER : MAKER_1_TICK_LOWER;
        bytes memory keptBefore = abi.encode(_tick(kept));
        vm.expectEmit(address(perp));
        emit IPerp.TickDeleted(deleted);
        _remove(posIds.maker1);
        assertEq(abi.encode(_tick(kept)), keptBefore);
        _assertCleared(deleted);
    }

    function _remove(uint256 posId) internal {
        Maker memory old = perp.makerDetails(posId);
        AdjustMakerParams memory params = adjustMakerParams(posId, 0, -int128(MAKER_1_LIQUIDITY));
        vm.prank(users.maker1);
        perp.adjustMaker(params);
        (uint128 liquidity,,) = StateLibrary.getPositionInfo(
            POOL_MANAGER, perp.poolId(), address(perp), old.tickLower, old.tickUpper, bytes32(posId)
        );
        assertEq(liquidity, 0, "removed maker salt has no V4 liquidity");
        _assertPoolReconciles();
    }

    /// @dev Reconstructs V4 records, tick totals, bitmap membership and active liquidity from live makers.
    function _assertPoolReconciles() internal view {
        int24[5] memory endpoints =
            [MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, int24(39_120)];
        (int24 currentTick,,, uint128 activeLiquidity) = perp.poolState();
        uint256 expectedActive;
        for (uint256 id = 1; id < perp.nextPosId(); ++id) {
            Maker memory maker = perp.makerDetails(id);
            if (maker.liquidity == 0) continue;
            (uint128 recorded,,) = StateLibrary.getPositionInfo(
                POOL_MANAGER, perp.poolId(), address(perp), maker.tickLower, maker.tickUpper, bytes32(id)
            );
            assertEq(recorded, maker.liquidity, "salted V4 position matches its own maker");
            if (currentTick >= maker.tickLower && currentTick < maker.tickUpper) expectedActive += maker.liquidity;
        }
        assertEq(activeLiquidity, expectedActive, "active pool liquidity equals in-range maker liquidity");

        for (uint256 i; i < endpoints.length; ++i) {
            int24 tick = endpoints[i];
            uint256 expectedGross;
            int256 expectedNet;
            for (uint256 id = 1; id < perp.nextPosId(); ++id) {
                Maker memory maker = perp.makerDetails(id);
                if (maker.tickLower == tick) {
                    expectedGross += maker.liquidity;
                    expectedNet += int256(uint256(maker.liquidity));
                }
                if (maker.tickUpper == tick) {
                    expectedGross += maker.liquidity;
                    expectedNet -= int256(uint256(maker.liquidity));
                }
            }
            (uint128 gross, int128 net) = StateLibrary.getTickLiquidity(POOL_MANAGER, perp.poolId(), tick);
            assertEq(gross, expectedGross, "tick gross is the sum of maker endpoints");
            assertEq(net, expectedNet, "tick net is lower liquidity minus upper liquidity");
            int24 compressed = tick / TICK_SPACING;
            uint256 word = StateLibrary.getTickBitmap(POOL_MANAGER, perp.poolId(), int16(compressed >> 8));
            bool initialized = word & (uint256(1) << uint8(uint24(compressed))) != 0;
            assertEq(initialized, expectedGross != 0, "bitmap retains shared endpoints and clears unused ones");
        }
    }

    function _tick(int24 tick) internal view returns (TickInfo memory) {
        return PerpMock(address(perp)).tickInfo(tick);
    }

    function _assertCleared(int24 tick) internal view {
        TickInfo memory empty;
        assertEq(abi.encode(_tick(tick)), abi.encode(empty));
    }
}
