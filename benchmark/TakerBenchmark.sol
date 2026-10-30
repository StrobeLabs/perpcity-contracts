// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { Capacity, OpenInterest } from "src/libraries/Structs.sol";
import { Benchmark } from "./Benchmark.sol";

/// @notice Gas benchmarks for taker actions. Writes benchmark/results/taker.md.
contract TakerBenchmark is Benchmark {
    /// @dev Utilization book: deep perp inventory just above the price and a thin USD range below it, so a long can
    /// buy far more perps than the band's below-price closing capacity started with.
    uint128 internal constant UTIL_ABOVE_MARGIN = 24_000e6;
    uint128 internal constant UTIL_ABOVE_LIQUIDITY = 40e9; // 39120..40050, ~$49.99..$54.87
    uint128 internal constant UTIL_BELOW_LIQUIDITY = 1.36e9; // 38100..39120, ~$45.15..$49.99

    function setUp() public override {
        super.setUp();
        resultsFile = "benchmark/results/taker.md";
    }

    function test_TakerBenchmark() external {
        _writeHeader("Taker", "benchmark/TakerBenchmark.sol");

        _writeSection(
            "openTaker",
            string.concat(
                "Opens 40 perps unless stated; the 2nd call opens a second identical position. Utilization rows use a ",
                "deep maker at $49.99-$54.87, a thin maker at $45.15-$49.99, and a long opened an hour earlier."
            )
        );
        _scenario(_openTaker_FirstLong);
        _scenario(_openTaker_FirstShort);
        _scenario(_openTaker_Long);
        _scenario(_openTaker_Short);
        _scenario(_openTaker_SameBlock);
        _scenario(_openTaker_AfterIdleWeek);
        _scenario(_openTaker_CrossTicks);
        _scenario(_openTaker_DenseBook);
        _scenario(_openTaker_Utilization0);
        _scenario(_openTaker_Utilization10);
        _scenario(_openTaker_Utilization50);
        _scenario(_openTaker_Utilization90);

        _writeSection("adjustTaker", "Adjusts the book's long or short.");
        _scenario(_adjustTaker_AddMargin);
        _scenario(_adjustTaker_RemoveMargin);
        _scenario(_adjustTaker_IncreaseLong);
        _scenario(_adjustTaker_ReduceLong);
        _scenario(_adjustTaker_IncreaseShort);
        _scenario(_adjustTaker_CloseLong);
        _scenario(_adjustTaker_CloseShort);
        _scenario(_adjustTaker_FlipLongToShort);
        _scenario(_adjustTaker_SameBlockAsOpen);
        _scenario(_adjustTaker_CloseAfterIdleWeek);

        _writeSection(
            "liquidateTaker",
            string.concat(
                "The book with twins. An hour later the index moves; keepers touch the market then and an hour before ",
                "the 1st call, which runs the stated time after the move."
            )
        );
        _scenario(_liquidateTaker_PartialLong);
        _scenario(_liquidateTaker_FullLong);
        _scenario(_liquidateTaker_FullLongBadDebt);
        _scenario(_liquidateTaker_FullShort);

        _writeSection(
            "backstopTaker",
            string.concat(
                "The book with twins. An hour later the index halves; keepers touch the market then and an hour ",
                "before the 1st call, which adds 10,000 USDC to the long a day after the move."
            )
        );
        _scenario(_backstopTaker_NewOwner);
        _scenario(_backstopTaker_SameOwner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     OPEN TAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _openTaker_FirstLong() internal {
        _seedMakers();
        _benchOpen("First in the market, long", 1 hours, TAKER_SIZE);
    }

    function _openTaker_FirstShort() internal {
        _seedMakers();
        _benchOpen("First in the market, short", 1 hours, -TAKER_SIZE);
    }

    function _openTaker_Long() internal {
        _seedBook(false);
        _benchOpen("Long", 1 hours, TAKER_SIZE);
    }

    function _openTaker_Short() internal {
        _seedBook(false);
        _benchOpen("Short", 1 hours, -TAKER_SIZE);
    }

    function _openTaker_SameBlock() internal {
        _seedBook(false);
        _benchOpen("Long, same block as the previous trade", 0, TAKER_SIZE);
    }

    function _openTaker_AfterIdleWeek() internal {
        _seedBook(false);
        _benchOpen("Long, 7 days after the previous action", 7 days, TAKER_SIZE);
    }

    function _openTaker_CrossTicks() internal {
        _seedBook(false);
        // Three makers whose upper ticks sit between the price and the narrow maker's upper tick.
        _openMaker(1000e6, NARROW_LOWER, 39_240, 1e9);
        _openMaker(1000e6, NARROW_LOWER, 39_330, 1e9);
        _openMaker(1000e6, NARROW_LOWER, 39_420, 1e9);
        _benchOpenReset("Long 100 perps, crosses 3 initialized ticks (reset)", 100e6);
        (int24 tick,,,) = perp.poolState();
        require(tick >= 39_420 && tick < NARROW_UPPER, "scenario: long did not cross exactly 3 ticks");
    }

    function _openTaker_DenseBook() internal {
        _seedBook(false);
        _seedLadder();
        _benchOpen("Long, 16 more initialized ticks in the price band", 1 hours, TAKER_SIZE);
    }

    function _openTaker_Utilization0() internal {
        _benchOpenAtUtilization(0);
    }

    function _openTaker_Utilization10() internal {
        _benchOpenAtUtilization(1.25e6);
    }

    function _openTaker_Utilization50() internal {
        _benchOpenAtUtilization(11e6);
    }

    function _openTaker_Utilization90() internal {
        _benchOpenAtUtilization(100e6);
    }

    /// @dev Opens the utilization book with `longOi` perps of long open interest. The row reports the long-side
    /// utilization the next hour accrues at: cached open interest over cached closing capacity.
    function _benchOpenAtUtilization(int256 longOi) internal {
        _openMaker(UTIL_ABOVE_MARGIN, 39_120, 40_050, UTIL_ABOVE_LIQUIDITY);
        _openMaker(TAKER_MARGIN, 38_100, 39_120, UTIL_BELOW_LIQUIDITY);
        _warmUp();
        if (longOi != 0) _openTaker(TAKER_MARGIN, longOi);

        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        uint256 utilizationPct = cap.long == 0 ? 100 : uint256(oi.long) * 100 / cap.long;
        _benchOpenReset(string.concat("Long, ", vm.toString(utilizationPct), "% long utilization (reset)"), TAKER_SIZE);
    }

    function _benchOpen(string memory scenario, uint256 wait, int256 perpDelta) internal {
        address holder = _newActor();
        _benchTwice(scenario, wait, holder, _openTakerCall(holder, perpDelta));
    }

    /// @dev Opens a taker, closes it an hour later, and an hour after that opens it again with the same inputs, so
    /// both opens run on the same market state.
    function _benchOpenReset(string memory scenario, int256 perpDelta) internal {
        address holder = _newActor();
        bytes memory open = _openTakerCall(holder, perpDelta);
        _wait(1 hours);
        uint256 firstGas = _measure(holder, open);
        _wait(1 hours);
        uint256 posId = perp.nextPosId() - 1;
        vm.prank(holder);
        perp.adjustTaker(_adjustTakerParams(posId, 0, -perpDelta));
        _wait(1 hours);
        _row(scenario, firstGas, _measure(holder, open));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    ADJUST TAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _adjustTaker_AddMargin() internal {
        _seedBook(false);
        _benchTwice("Add 100 USDC margin", 1 hours, longTaker, _adjustTakerCall(longTakerId, 100e6, 0));
    }

    function _adjustTaker_RemoveMargin() internal {
        _seedBook(false);
        _benchTwice("Remove 100 USDC margin", 1 hours, longTaker, _adjustTakerCall(longTakerId, -100e6, 0));
    }

    function _adjustTaker_IncreaseLong() internal {
        _seedBook(false);
        _benchTwice("Increase long by 10 perps", 1 hours, longTaker, _adjustTakerCall(longTakerId, 0, 10e6));
    }

    function _adjustTaker_ReduceLong() internal {
        _seedBook(false);
        _benchTwice("Reduce long by 10 perps", 1 hours, longTaker, _adjustTakerCall(longTakerId, 0, -10e6));
    }

    function _adjustTaker_IncreaseShort() internal {
        _seedBook(false);
        _benchTwice("Increase short by 10 perps", 1 hours, shortTaker, _adjustTakerCall(shortTakerId, 0, -10e6));
    }

    function _adjustTaker_CloseLong() internal {
        _seedBook(true);
        _benchPair(
            "Close long (twin)",
            1 hours,
            longTaker,
            _adjustTakerCall(longTakerId, 0, -TAKER_SIZE),
            _adjustTakerCall(twinLongId, 0, -TAKER_SIZE)
        );
    }

    function _adjustTaker_CloseShort() internal {
        _seedBook(true);
        _benchPair(
            "Close short (twin)",
            1 hours,
            shortTaker,
            _adjustTakerCall(shortTakerId, 0, TAKER_SIZE),
            _adjustTakerCall(twinShortId, 0, TAKER_SIZE)
        );
    }

    function _adjustTaker_FlipLongToShort() internal {
        _seedBook(true);
        _benchPair(
            "Flip long to short (twin)",
            1 hours,
            longTaker,
            _adjustTakerCall(longTakerId, 0, -2 * TAKER_SIZE),
            _adjustTakerCall(twinLongId, 0, -2 * TAKER_SIZE)
        );
    }

    function _adjustTaker_SameBlockAsOpen() internal {
        _seedBook(false);
        (uint256 posId, address holder) = _openTaker(TAKER_MARGIN, TAKER_SIZE);
        _benchTwice("Add 100 USDC margin, same block as the open", 0, holder, _adjustTakerCall(posId, 100e6, 0));
    }

    function _adjustTaker_CloseAfterIdleWeek() internal {
        _seedBook(true);
        _benchPair(
            "Close long, 7 days after the previous action (twin)",
            7 days,
            longTaker,
            _adjustTakerCall(longTakerId, 0, -TAKER_SIZE),
            _adjustTakerCall(twinLongId, 0, -TAKER_SIZE)
        );
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  LIQUIDATE TAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _liquidateTaker_PartialLong() internal {
        _seedBook(true);
        _shockIndex(11, 20, 4 hours);
        _benchTwice(
            "Long, partial 5%, 4 hours after a 45% drop",
            1 hours,
            users.liquidator,
            _liquidateCall(longTakerId, TAKER_PERPS / 20)
        );
    }

    function _liquidateTaker_FullLong() internal {
        _seedBook(true);
        _shockIndex(14, 25, 1 days);
        _benchPair(
            "Long, full, 1 day after a 44% drop, solvent (twin)",
            1 hours,
            users.liquidator,
            _liquidateCall(longTakerId, TAKER_PERPS),
            _liquidateCall(twinLongId, TAKER_PERPS)
        );
        require(perp.solvencyState().badDebt == 0, "scenario: liquidation booked bad debt");
    }

    function _liquidateTaker_FullLongBadDebt() internal {
        _seedBook(true);
        _shockIndex(1, 2, 1 days);
        require(perp.previewPosition(longTakerId).equity < 0, "scenario: long is solvent");
        _benchPair(
            "Long, full, 1 day after a 50% drop, insolvent (twin)",
            1 hours,
            users.liquidator,
            _liquidateCall(longTakerId, TAKER_PERPS),
            _liquidateCall(twinLongId, TAKER_PERPS)
        );
        require(perp.solvencyState().badDebt != 0, "scenario: liquidation booked no bad debt");
    }

    function _liquidateTaker_FullShort() internal {
        _seedBook(true);
        _shockIndex(3, 2, 4 hours);
        _benchPair(
            "Short, full, 4 hours after a 50% rise, solvent (twin)",
            1 hours,
            users.liquidator,
            _liquidateCall(shortTakerId, TAKER_PERPS),
            _liquidateCall(twinShortId, TAKER_PERPS)
        );
        require(perp.solvencyState().badDebt == 0, "scenario: liquidation booked bad debt");
    }

    function _liquidateCall(uint256 posId, uint128 perpAmount) internal view returns (bytes memory) {
        return abi.encodeCall(IPerp.liquidateTaker, (posId, users.liquidationFeeRecipient, perpAmount));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   BACKSTOP TAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _backstopTaker_NewOwner() internal {
        _seedBook(true);
        _shockIndex(1, 2, 1 days);
        _benchPair(
            "New owner (twin)",
            1 hours,
            users.liquidator,
            _backstopCall(longTakerId, users.positionRecipient),
            _backstopCall(twinLongId, users.positionRecipient)
        );
    }

    function _backstopTaker_SameOwner() internal {
        _seedBook(true);
        _shockIndex(1, 2, 1 days);
        _benchPair(
            "Recipient is the current owner (twin)",
            1 hours,
            users.liquidator,
            _backstopCall(longTakerId, longTaker),
            _backstopCall(twinLongId, longTaker)
        );
    }

    function _backstopCall(uint256 posId, address recipient) internal pure returns (bytes memory) {
        return abi.encodeCall(IPerp.backstopTaker, (posId, 10 * TAKER_MARGIN, recipient, DEADLINE));
    }
}
