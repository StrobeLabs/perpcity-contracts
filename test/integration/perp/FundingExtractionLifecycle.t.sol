// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { Q96, USDC } from "src/libraries/Constants.sol";
import { AdjustMakerParams, AdjustTakerParams, Cumulatives, Modules, SolvencyState } from "src/libraries/Structs.sol";
import { Funding } from "src/modules/Funding.sol";
import { Base } from "./../../Base.sol";
import { FixedBeacon } from "./../../mocks/Beacon.sol";

/// @dev End-to-end regression for fragmented maker funding, in the reported fragmentation shape and with the module
/// parameters the fix was verified against: the dynamic fees, production funding and the default ratios, band and
/// premium. The old per-position reconstruction made the final equity-coverage assertion fail.
contract FundingExtractionLifecycleTest is Base {
    using SafeTransferLib for address;

    uint256 internal constant FRAGMENTS = 100;
    uint128 internal constant FRAGMENT_MARGIN = 5e6;
    uint128 internal constant FRAGMENT_LIQUIDITY = 20_000;
    uint128 internal constant HONEST_MARGIN = 1000e6;
    uint128 internal constant HONEST_LIQUIDITY = 10_000_000;
    uint128 internal constant TAKER_MARGIN = 100e6;
    int256 internal constant TAKER_PERP_DELTA = 50;
    uint256 internal constant INDEX = 100_000 * Q96;
    int24 internal constant TICK_LOWER = 113_340;
    int24 internal constant TICK_UPPER = 116_940;

    uint256 internal honestMakerId;
    uint256 internal takerId;
    uint256[] internal fragmentedMakerIds;

    function setUp() public override {
        super.setUp();

        Modules memory m = modules;
        m.beacon = new FixedBeacon(INDEX);
        m.fees = deployDynamicFees();
        m.funding = new Funding(users.owner, MAX_FUNDING_PER_DAY_PERCENT, FUNDING_RATE_MULTIPLIER);
        perp = createPerp(m);

        honestMakerId = _openMaker(users.maker1, HONEST_MARGIN, HONEST_LIQUIDITY);

        for (uint256 i; i < FRAGMENTS; ++i) {
            fragmentedMakerIds.push(_openMaker(users.attacker, FRAGMENT_MARGIN, FRAGMENT_LIQUIDITY));
        }
        takerId = openTaker(
            takerParams(users.attacker, TAKER_MARGIN, TAKER_PERP_DELTA, boundUSwapFeeAtIndex(TAKER_PERP_DELTA, INDEX))
        );
    }

    // Happy paths

    function test_adjustMaker_FragmentedMakerCannotExtractHonestCollateral() public {
        uint256 balanceBefore = USDC.balanceOf(users.attacker);
        for (uint256 day; day <= 365; ++day) {
            skip(1 days);
            perp.touch();
        }

        Cumulatives memory accrued = perp.cumulatives();
        assertNotEq(accrued.fundingX96, 0, "scenario did not accrue funding");
        _assertActiveEquityCovered();

        vm.startPrank(users.attacker);
        _closeTaker(takerId);
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            _closeMaker(fragmentedMakerIds[i]);
        }
        vm.stopPrank();

        uint256 attackerDeposit = FRAGMENT_MARGIN * FRAGMENTS + TAKER_MARGIN;
        assertLe(
            USDC.balanceOf(users.attacker),
            balanceBefore + attackerDeposit,
            "fragmentation extracted unposted collateral"
        );
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            assertEq(perp.positionOwner(fragmentedMakerIds[i]), address(0), "fragmented maker remained active");
        }
        assertEq(perp.positionOwner(takerId), address(0), "taker remained active");
        assertEq(perp.positionOwner(honestMakerId), users.maker1, "honest depth provider unexpectedly exited");
        _assertActiveEquityCovered();
    }

    // Helpers

    function _openMaker(address holder, uint128 margin, uint128 liquidity) internal returns (uint256) {
        return openMaker(makerParams(holder, margin, TICK_LOWER, TICK_UPPER, liquidity));
    }

    /// @dev Closes a year after the open, past the default deadline.
    function _closeTaker(uint256 posId) internal {
        int256 perpDelta = -int256(perp.positions(posId).delta.amount0());
        AdjustTakerParams memory params = adjustTakerParams(posId, 0, perpDelta, true);
        params.maxTotalFee = boundUSwapFeeAtIndex(perpDelta, INDEX);
        params.deadline = uint64(block.timestamp);
        perp.adjustTaker(params);
    }

    /// @dev Closes a year after the open, past the default deadline.
    function _closeMaker(uint256 posId) internal {
        AdjustMakerParams memory params = adjustMakerParams(posId, 0, -int128(perp.makerDetails(posId).liquidity));
        params.deadline = uint64(block.timestamp);
        perp.adjustMaker(params);
        if (perp.positionOwner(posId) != address(0)) _closeTaker(posId);
    }

    function _assertActiveEquityCovered() internal view {
        int256 totalEquity;
        if (perp.positionOwner(honestMakerId) != address(0)) {
            totalEquity += perp.previewPosition(honestMakerId).equity;
        }
        if (perp.positionOwner(takerId) != address(0)) totalEquity += perp.previewPosition(takerId).equity;
        for (uint256 i; i < fragmentedMakerIds.length; ++i) {
            if (perp.positionOwner(fragmentedMakerIds[i]) != address(0)) {
                totalEquity += perp.previewPosition(fragmentedMakerIds[i]).equity;
            }
        }

        SolvencyState memory solvency = perp.solvencyState();
        int256 backing = int256(uint256(solvency.totalMargin) + uint256(solvency.badDebt));
        assertLe(totalEquity, backing + 1, "active equity exceeded recognised backing");
    }
}
