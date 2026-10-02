// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";
import {Vm} from "forge-std/Vm.sol";

contract TickCrossingBoundaryTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    int24 internal constant BOUNDARY = 39120;
    int24 internal constant LOWER = 38700;
    int24 internal constant UPPER = 39540;
    uint128 internal constant LIQUIDITY = 335000000;

    Perp internal perp;
    uint256 internal makerA;
    uint256 internal makerB;

    function setUp() public override {
        super.setUp();
        uint256 sqrtLower = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint256 sqrtUpper = TickMath.getSqrtPriceAtTick(BOUNDARY + 1);
        uint256 sqrtMid = sqrtLower + (sqrtUpper - sqrtLower) / 2;
        Modules memory m = modules;
        m.beacon = new IdentityBeacon(ecdsaVerifier, sqrtMid.fullMulDiv(sqrtMid, Q96));
        m.fees = new FlatFees(0, 0, 0, 0, 0, 0);
        vm.mockCall(address(FUNDING), abi.encodeWithSelector(IFunding.funding.selector), abi.encode(int88(1e18)));
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, m, EMA_WINDOW, "tickcross")
        );
        makerA = _openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, LOWER, BOUNDARY);
        makerB = _openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, BOUNDARY, UPPER);
        (int24 tick,,,) = perp.poolState();
        assertEq(tick, BOUNDARY, "pool starts at the initialized maker boundary");
        skip(1 days);
    }

    function test_zeroForOneCrossingBoundary_PreservesAccruedFunding() public {
        _assertFundingContinuity(-0.3e6, -1);
    }

    function test_zeroForOneStayingAboveBoundary_DoesNotCross() public {
        _assertFundingContinuity(-0.001e6, 0);
    }

    function test_oneForZero_PreservesAccruedFunding() public {
        _assertFundingContinuity(0.3e6, 1);
    }

    /// @dev A swap with no elapsed time cannot change the funding makers earned before that swap.
    /// Zero swap and utilization fees isolate the settled funding in the two margin balances.
    function _assertFundingContinuity(int256 amount, int256 direction) internal {
        uint256 snapshot = vm.snapshotState();
        _settleMakers();
        uint128 expectedA = perp.positions(makerA).margin;
        uint128 expectedB = perp.positions(makerB).margin;
        assertGt(perp.cumulatives().fundingX96, 0, "nonzero funding must accrue before the crossing");
        assertTrue(vm.revertToState(snapshot));

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        vm.recordLogs();
        perp.openTaker(OpenTakerParams(TAKER_1_HOLDER, TAKER_1_MARGIN, amount, amount < 0 ? 0 : MAX_AMT1_IN));
        vm.stopPrank();
        (int24 endingTick,,,) = perp.poolState();
        if (direction < 0) assertLt(endingTick, BOUNDARY, "swap crosses the starting boundary downward");
        else if (direction > 0) assertGt(endingTick, BOUNDARY, "swap moves upward from the starting boundary");
        else assertEq(endingTick, BOUNDARY, "small swap stays above the boundary");

        _assertTicksCrossedEvent(endingTick, amount < 0);
        _settleMakers();
        assertEq(perp.positions(makerA).margin, expectedA, "below-boundary maker keeps its accrued funding");
        assertEq(perp.positions(makerB).margin, expectedB, "above-boundary maker keeps its accrued funding");
    }

    function _assertTicksCrossedEvent(int24 endingTick, bool zeroForOne) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(perp) || logs[i].topics[0] != keccak256("TicksCrossed(int24,int24,bool)")) {
                continue;
            }
            (int24 start, int24 end, bool direction) = abi.decode(logs[i].data, (int24, int24, bool));
            assertEq(start, BOUNDARY, "event reports the original starting tick");
            assertEq(end, endingTick, "event reports the pool's ending tick");
            assertEq(direction, zeroForOne, "event reports the swap direction");
            count++;
        }
        assertEq(count, endingTick == BOUNDARY ? 0 : 1, "event fires only when the pool tick changes");
    }

    function _openMaker(address opener, address holder, int24 lower, int24 upper) internal returns (uint256 posId) {
        deal(USDC, opener, 400e6);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), 400e6);
        posId = perp.openMaker(OpenMakerParams(holder, 400e6, lower, upper, LIQUIDITY, MAX_AMT0_IN, MAX_AMT1_IN));
        vm.stopPrank();
    }

    function _settleMakers() internal {
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(AdjustMakerParams(makerA, 0, 0, 0, 0));
        vm.prank(MAKER_2_HOLDER);
        perp.adjustMaker(AdjustMakerParams(makerB, 0, 0, 0, 0));
    }
}
