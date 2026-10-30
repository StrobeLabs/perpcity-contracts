// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { Benchmark } from "./Benchmark.sol";

/// @notice Gas benchmarks for maker actions. Writes benchmark/results/maker.md.
contract MakerBenchmark is Benchmark {
    int24 internal constant BELOW_LOWER = 37_500; // ~$42.52
    int24 internal constant NEW_LOWER = 38_400; // ~$46.51
    int24 internal constant NEW_UPPER = 39_840; // ~$53.72
    int24 internal constant ABOVE_UPPER = 40_500; // ~$57.39
    uint128 internal constant NEW_LIQUIDITY = 10e9;

    function setUp() public override {
        super.setUp();
        resultsFile = "benchmark/results/maker.md";
    }

    function test_MakerBenchmark() external {
        _writeHeader("Maker", "benchmark/MakerBenchmark.sol");

        _writeSection(
            "openMaker",
            string.concat(
                "New makers post 12,000 USDC: in range $46.51-$53.72, below the price $42.52-$46.51, above it ",
                "$53.72-$57.39. The 2nd call opens a second identical position."
            )
        );
        _scenario(_openMaker_FirstInPerp);
        _scenario(_openMaker_InRange);
        _scenario(_openMaker_InitializedTicks);
        _scenario(_openMaker_BelowPrice);
        _scenario(_openMaker_AbovePrice);
        _scenario(_openMaker_SameBlock);
        _scenario(_openMaker_AfterIdleWeek);
        _scenario(_openMaker_DenseBook);

        _writeSection("adjustMaker", "Adjusts the book's narrow maker unless stated.");
        _scenario(_adjustMaker_AddMargin);
        _scenario(_adjustMaker_RemoveMargin);
        _scenario(_adjustMaker_AddLiquidity);
        _scenario(_adjustMaker_RemoveLiquidity);
        _scenario(_adjustMaker_RemoveAllConverts);
        _scenario(_adjustMaker_RemoveAllCloses);
        _scenario(_adjustMaker_SameBlockAsOpen);
        _scenario(_adjustMaker_AfterIdleWeek);

        _writeSection(
            "liquidateMaker",
            string.concat(
                "The book without the short, with a twin narrow maker and two 40-perp longs. An hour later the index ",
                "rises 50%; keepers touch the market then and an hour before the 1st call, which runs a week after the ",
                "move."
            )
        );
        _scenario(_liquidateMaker_Partial);
        _scenario(_liquidateMaker_Full);

        _writeSection(
            "backstopMaker",
            string.concat("Same setup as `liquidateMaker`; the 1st call adds 12,000 USDC a week after the move.")
        );
        _scenario(_backstopMaker_NewOwner);
        _scenario(_backstopMaker_SameOwner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     OPEN MAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _openMaker_FirstInPerp() internal {
        _benchOpen("First in the market, in range", 1 hours, NARROW_LOWER, NARROW_UPPER, NARROW_LIQUIDITY);
    }

    function _openMaker_InRange() internal {
        _seedBook(false);
        _benchOpen("In range, new ticks", 1 hours, NEW_LOWER, NEW_UPPER, NEW_LIQUIDITY);
    }

    function _openMaker_InitializedTicks() internal {
        _seedBook(false);
        _benchOpen("In range, ticks already initialized", 1 hours, NARROW_LOWER, NARROW_UPPER, NEW_LIQUIDITY);
    }

    function _openMaker_BelowPrice() internal {
        _seedBook(false);
        _benchOpen("Below the price, new ticks", 1 hours, BELOW_LOWER, NEW_LOWER, NEW_LIQUIDITY);
    }

    function _openMaker_AbovePrice() internal {
        _seedBook(false);
        _benchOpen("Above the price, new ticks", 1 hours, NEW_UPPER, ABOVE_UPPER, NEW_LIQUIDITY);
    }

    function _openMaker_SameBlock() internal {
        _seedBook(false);
        _benchOpen("In range, new ticks, same block as the previous trade", 0, NEW_LOWER, NEW_UPPER, NEW_LIQUIDITY);
    }

    function _openMaker_AfterIdleWeek() internal {
        _seedBook(false);
        _benchOpen("In range, new ticks, 7 days after the previous action", 7 days, NEW_LOWER, NEW_UPPER, NEW_LIQUIDITY);
    }

    function _openMaker_DenseBook() internal {
        _seedBook(false);
        _seedLadder();
        _benchOpen(
            "In range, new ticks, 16 more initialized ticks in the price band",
            1 hours,
            NEW_LOWER,
            NEW_UPPER,
            NEW_LIQUIDITY
        );
    }

    function _benchOpen(
        string memory scenario,
        uint256 wait,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    )
        internal
    {
        address holder = _newActor();
        _benchTwice(scenario, wait, holder, _openMakerCall(holder, tickLower, tickUpper, liquidity));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    ADJUST MAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _adjustMaker_AddMargin() internal {
        _seedBook(false);
        _benchTwice("Add 500 USDC margin", 1 hours, narrowMaker, _adjustMakerCall(narrowMakerId, 500e6, 0));
    }

    function _adjustMaker_RemoveMargin() internal {
        _seedBook(false);
        _benchTwice("Remove 500 USDC margin", 1 hours, narrowMaker, _adjustMakerCall(narrowMakerId, -500e6, 0));
    }

    function _adjustMaker_AddLiquidity() internal {
        _seedBook(false);
        _benchTwice(
            "Add 5% liquidity", 1 hours, narrowMaker, _adjustMakerCall(narrowMakerId, 0, int128(NARROW_LIQUIDITY / 20))
        );
    }

    function _adjustMaker_RemoveLiquidity() internal {
        _seedBook(false);
        _benchTwice(
            "Remove 25% of the liquidity",
            1 hours,
            narrowMaker,
            _adjustMakerCall(narrowMakerId, 0, -int128(NARROW_LIQUIDITY / 4))
        );
    }

    function _adjustMaker_RemoveAllConverts() internal {
        _seedBook(true);
        _benchPair(
            "Remove all liquidity, converts to a taker (twin)",
            1 hours,
            narrowMaker,
            _adjustMakerCall(narrowMakerId, 0, -int128(NARROW_LIQUIDITY)),
            _adjustMakerCall(twinNarrowId, 0, -int128(NARROW_LIQUIDITY))
        );
        require(
            perp.positionOwner(narrowMakerId) == narrowMaker && perp.positionOwner(twinNarrowId) == narrowMaker,
            "scenario: maker did not convert"
        );
    }

    function _adjustMaker_RemoveAllCloses() internal {
        _seedBook(false);
        (uint256 posId, address holder) = _openMaker(MAKER_MARGIN, BELOW_LOWER, NEW_LOWER, NEW_LIQUIDITY);
        uint256 twinId = _openMakerAs(holder, MAKER_MARGIN, BELOW_LOWER, NEW_LOWER, NEW_LIQUIDITY);
        _benchPair(
            "Remove all liquidity of a below-price maker, closes (twin)",
            1 hours,
            holder,
            _adjustMakerCall(posId, 0, -int128(NEW_LIQUIDITY)),
            _adjustMakerCall(twinId, 0, -int128(NEW_LIQUIDITY))
        );
        require(
            perp.positionOwner(posId) == address(0) && perp.positionOwner(twinId) == address(0),
            "scenario: maker did not close"
        );
    }

    function _adjustMaker_SameBlockAsOpen() internal {
        _seedBook(false);
        (uint256 posId, address holder) = _openMaker(MAKER_MARGIN, NEW_LOWER, NEW_UPPER, NEW_LIQUIDITY);
        _benchTwice("Add 500 USDC margin, same block as the open", 0, holder, _adjustMakerCall(posId, 500e6, 0));
    }

    function _adjustMaker_AfterIdleWeek() internal {
        _seedBook(false);
        _benchTwice(
            "Add 500 USDC margin, 7 days after the previous action",
            7 days,
            narrowMaker,
            _adjustMakerCall(narrowMakerId, 500e6, 0)
        );
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  LIQUIDATE MAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _liquidateMaker_Partial() internal {
        _seedUnderwaterMakers(1 weeks);
        _benchTwice(
            "Partial, 10% of the liquidity",
            1 hours,
            users.liquidator,
            _liquidateCall(narrowMakerId, NARROW_LIQUIDITY / 10)
        );
    }

    function _liquidateMaker_Full() internal {
        _seedUnderwaterMakers(1 weeks);
        _benchPair(
            "Full, converts to a taker (twin)",
            1 hours,
            users.liquidator,
            _liquidateCall(narrowMakerId, NARROW_LIQUIDITY),
            _liquidateCall(twinNarrowId, NARROW_LIQUIDITY)
        );
        require(
            perp.positions(narrowMakerId).delta.amount0() < 0 && perp.positions(twinNarrowId).delta.amount0() < 0,
            "scenario: maker did not convert to a short"
        );
    }

    /// @dev The book without the short: the narrow maker and its twin sell to two 40-perp longs, then the index rises
    /// 50% and funding drains the makers for `delay`.
    function _seedUnderwaterMakers(uint256 delay) internal {
        _openMaker(MAKER_MARGIN, WIDE_LOWER, WIDE_UPPER, WIDE_LIQUIDITY);
        _warmUp();
        _openNarrowMaker(true);
        _wait(1 hours);
        (longTakerId, longTaker) = _openTaker(TAKER_MARGIN, TAKER_SIZE);
        _openTakerAs(longTaker, TAKER_MARGIN, TAKER_SIZE);
        _shockIndex(3, 2, delay);
    }

    function _liquidateCall(uint256 posId, uint128 liquidity) internal view returns (bytes memory) {
        return abi.encodeCall(IPerp.liquidateMaker, (posId, users.liquidationFeeRecipient, liquidity));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   BACKSTOP MAKER
    //////////////////////////////////////////////////////////////////////////*/

    function _backstopMaker_NewOwner() internal {
        _seedUnderwaterMakers(1 weeks);
        _benchPair(
            "New owner (twin)",
            1 hours,
            users.liquidator,
            _backstopCall(narrowMakerId, users.positionRecipient),
            _backstopCall(twinNarrowId, users.positionRecipient)
        );
    }

    function _backstopMaker_SameOwner() internal {
        _seedUnderwaterMakers(1 weeks);
        _benchPair(
            "Recipient is the current owner (twin)",
            1 hours,
            users.liquidator,
            _backstopCall(narrowMakerId, narrowMaker),
            _backstopCall(twinNarrowId, narrowMaker)
        );
    }

    function _backstopCall(uint256 posId, address recipient) internal pure returns (bytes memory) {
        return abi.encodeCall(IPerp.backstopMaker, (posId, MAKER_MARGIN, recipient, DEADLINE));
    }
}
