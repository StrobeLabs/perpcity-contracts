// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";

import { INT_Q96 } from "src/libraries/Constants.sol";
import { Modules } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";
import { SettableFunding } from "../../mocks/Funding.sol";

/// @dev V4 rounds each liquidity change against the maker, so an attacker churning liquidity is left with a short perp
/// residue after a full removal. Funding reads the raw perp balance, so that residue pays and receives funding and
/// cannot hedge a funded long. The correction socializes the unmatched dust across makers.
contract ResidueFundingTest is Base {
    using SafeCastLib for *;

    /// @dev One USDC per perp atom per day, so a few atoms of residue settle far above rounding dust.
    int88 internal constant RATE = 1e24;
    uint256 internal constant CHURN_ROUNDS = 16;
    int128 internal constant CHURN_LIQUIDITY = int128(MAKER_1_LIQUIDITY / 10);
    uint128 internal constant ATTACKER_MARGIN = 200e6;

    SettableFunding internal fundingModule;
    uint256 internal attackerId;

    function setUp() public override {
        super.setUp();
        fundingModule = new SettableFunding();
        vm.label(address(fundingModule), "fundingModule");
        Modules memory m = modules;
        m.funding = fundingModule;
        perp = createPerp(m);

        openMaker2();

        attackerId = openMaker(
            makerParams(users.attacker, ATTACKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY)
        );
        vm.startPrank(users.attacker);
        for (uint256 i; i < CHURN_ROUNDS; ++i) {
            _adjustMaker(CHURN_LIQUIDITY);
            _adjustMaker(-CHURN_LIQUIDITY);
        }
        vm.stopPrank();
    }

    // Happy paths

    function test_adjustMaker_ConvertedResiduePaysFunding() public {
        vm.prank(users.attacker);
        _adjustMaker(-int128(MAKER_1_LIQUIDITY));
        _assertBaseCarriesResidue();

        (uint256 longId, uint128 residue) = _hedgeConvertedResidue();
        _accrueOneDay(-RATE);

        int256 longFunding = perp.previewPosition(longId).pendingFunding;
        int256 residueFunding = perp.previewPosition(attackerId).pendingFunding;
        int256 makerFunding = perp.previewPosition(posIds.maker2).pendingFunding;
        assertLt(longFunding, 0, "long received no funding");
        assertGt(residueFunding, 0, "residue paid no funding");
        assertGe(residueFunding + longFunding, 0, "residue hedged a funded long");
        // The swap leaves the maker shorter; the residue's charge is paid back through the correction.
        // What remains is the swap's own inventory funding, not the whole residue bill.
        assertLt(makerFunding, residueFunding / 2, "maker bore the residue charge");
        assertEq(residue, uint256(int256(-longFunding) / 1e6).toUint128(), "hedge size drifted from the residue");
    }

    /// @dev A credit on the dust short is a real funding payment, billed to makers through the correction.
    function test_adjustMaker_PositiveFundingCreditsResidueThroughMakers() public {
        vm.prank(users.attacker);
        _adjustMaker(-int128(MAKER_1_LIQUIDITY));
        _assertBaseCarriesResidue();
        _convertedResidue();

        _accrueOneDay(RATE);

        int256 residueFunding = perp.previewPosition(attackerId).pendingFunding;
        int256 makerFunding = perp.previewPosition(posIds.maker2).pendingFunding;
        assertLt(residueFunding, 0, "residue was not credited");
        assertGt(makerFunding, 0, "makers were not billed for the residue credit");
        assertApproxEqAbs(residueFunding + makerFunding, 0, 1, "residue credit was not paid by makers");
    }

    // Helpers

    /// @dev Opens, as the attacker, a long the size of the converted residue.
    function _hedgeConvertedResidue() internal returns (uint256 longId, uint128 residue) {
        residue = _convertedResidue();
        longId = openTaker(takerParams(users.attacker, TAKER_1_MARGIN, int256(uint256(residue)), type(uint256).max));
    }

    /// @dev The aggregate funded base equals the two positions' raw perp balances, residue included.
    function _assertBaseCarriesResidue() internal view {
        int256 rawPerps =
            int256(perp.positions(attackerId).delta.amount0()) + perp.positions(posIds.maker2).delta.amount0();
        assertEq(perp.fundingState().baseX96, rawPerps * INT_Q96, "funding base left the rounding residue out");
    }

    function _convertedResidue() internal view returns (uint128) {
        assertEq(perp.makerDetails(attackerId).liquidity, 0, "position did not convert");
        int128 amount0 = perp.positions(attackerId).delta.amount0();
        assertLt(amount0, 0, "churn left no short residue");
        return uint128(-amount0);
    }

    function _accrueOneDay(int88 rate) internal {
        fundingModule.setRate(rate);
        perp.touch();
        skip(1 days);
    }

    /// @dev Adjusts the attacker's liquidity; the caller pranks the attacker.
    function _adjustMaker(int128 liquidityDelta) internal {
        perp.adjustMaker(adjustMakerParams(attackerId, 0, liquidityDelta));
    }
}
