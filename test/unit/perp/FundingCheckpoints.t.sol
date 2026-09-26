// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Funding} from "src/modules/Funding.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {
    Cumulatives,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    PositionPreview,
    Rates
} from "src/libraries/Structs.sol";
import {Q96, USDC, WAD} from "src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

/// @dev Funding must not depend on how an interval is split into touches.
contract FundingCheckpointsTest is Base {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    uint24 internal constant WINDOW = 1 hours;
    uint256 internal constant KEEPER_INTERVAL = 4 hours;
    uint256 internal constant ATTACKER_TOUCHES = 24;
    uint128 internal constant MAKER_MARGIN = 2_000e6;
    uint128 internal constant MAKER_LIQUIDITY = 20 * MAKER_1_LIQUIDITY;
    int256 internal constant LONG_SIZE = 5e6;

    Perp internal market;
    uint256 internal takerId;
    uint256 internal makerId;

    struct Outcome {
        Rates rates;
        Cumulatives cumls;
        PositionPreview taker;
        PositionPreview maker;
    }

    function setUp() public override {
        super.setUp();

        // Deploy funding, pricing, and price-impact parameters.
        Modules memory m = modules;
        m.funding = new Funding(address(this), 0.05e18, 1e18);
        m.pricing = new Pricing(address(this), 0.02e18);
        m.priceImpact = new PriceImpact(address(this), 0.02e18);
        market = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                m,
                WINDOW,
                LATENCY,
                bytes32("funding-checkpoints"),
                openWithdrawalConfig()
            )
        );

        OpenMakerParams memory makerParams = maker1Params;
        makerParams.margin = MAKER_MARGIN;
        makerParams.liquidity = MAKER_LIQUIDITY;
        deal(USDC, MAKER_1_OPENER, MAKER_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(market), type(uint256).max);
        makerId = market.openMaker(makerParams);
        vm.stopPrank();

        // A long lifts the AMM above the index, so the funding rate climbs while nobody trades.
        deal(USDC, TAKER_1_OPENER, 100e6);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(market), type(uint256).max);
        takerId = market.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: 100e6,
                perpDelta: LONG_SIZE,
                amt1Limit: type(uint256).max,
                maxTotalFee: type(uint256).max,
                deadline: uint64(block.timestamp)
            })
        );
        vm.stopPrank();
    }

    function test_fundingIndependentOfTouchCadence() public {
        uint256 start = vm.snapshotState();

        skip(KEEPER_INTERVAL);
        market.touch();
        Outcome memory keeper = _outcome();

        vm.revertToState(start);
        for (uint256 i; i < ATTACKER_TOUCHES; ++i) {
            skip(KEEPER_INTERVAL / ATTACKER_TOUCHES);
            market.touch();
        }

        _assertSameOutcome(_outcome(), keeper);
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_fundingIndependentOfTouchSchedule(uint256[8] memory gaps) public {
        uint256 start = vm.snapshotState();

        skip(KEEPER_INTERVAL);
        market.touch();
        Outcome memory keeper = _outcome();

        vm.revertToState(start);
        uint256 remaining = KEEPER_INTERVAL;
        for (uint256 i; i < gaps.length; ++i) {
            uint256 gap = _bound(gaps[i], 0, remaining);
            remaining -= gap;
            skip(gap);
            market.touch();
        }
        skip(remaining);
        market.touch();

        _assertSameOutcome(_outcome(), keeper);
    }

    /// @dev Uncapped, unit multiplier, flat EMAs, premium p: size q owes q * p * (dt - W(1 - e^(-dt/W))) / 1 day.
    function test_fundingMatchesContinuousIntegral() public {
        (,, uint256 ammPrice,) = market.poolState();
        uint256 premium = ammPrice - INITIAL_INDEX;

        skip(KEEPER_INTERVAL);
        market.touch();

        uint256 decay = uint256(FixedPointMathLib.expWad(-int256(KEEPER_INTERVAL * WAD / WINDOW)));
        uint256 effectiveSeconds = KEEPER_INTERVAL * WAD - WINDOW * (WAD - decay);
        uint256 expected = uint256(LONG_SIZE).fullMulDiv(premium, Q96).fullMulDiv(effectiveSeconds, 1 days * WAD);
        // Settlement rounds against the payer.
        assertApproxEqAbs(uint256(market.previewPosition(takerId).pendingFunding), expected, 1);
    }

    function _assertSameOutcome(Outcome memory actual, Outcome memory expected) internal pure {
        // Same final rate and mark, up to EMA rounding...
        assertApproxEqRel(actual.rates.fundingPerDay, expected.rates.fundingPerDay, 1, "rate");
        assertApproxEqRel(actual.rates.lastMark, expected.rates.lastMark, 1, "mark");
        // ...and the same funding, up to an atom per side.
        assertGt(expected.taker.pendingFunding, 0.1e6, "longs pay a material amount");
        assertApproxEqAbs(actual.taker.pendingFunding, expected.taker.pendingFunding, 2, "taker funding");
        assertApproxEqAbs(actual.maker.pendingFunding, expected.maker.pendingFunding, 2, "maker funding");
        assertApproxEqRel(actual.cumls.fundingX96, expected.cumls.fundingX96, 1e6, "cumulative funding");
        assertEq(actual.taker.liquidatable, expected.taker.liquidatable, "liquidatable");
    }

    function _outcome() internal view returns (Outcome memory o) {
        o.rates = market.rates();
        o.cumls = market.cumulatives();
        o.taker = market.previewPosition(takerId);
        o.maker = market.previewPosition(makerId);
    }
}
