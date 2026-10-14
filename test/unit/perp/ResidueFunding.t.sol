// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {INT_Q96} from "src/libraries/Constants.sol";
import {AdjustMakerParams, Modules, OpenMakerParams, OpenTakerParams} from "src/libraries/Structs.sol";
import {SettableFunding, SettableMarginRatios} from "../../utils/PerpTestModules.sol";

/// @dev Regression for issue #364. V4 rounds each liquidity change against the maker. Funding reads the raw perp
/// balance, so that short residue pays and receives funding and cannot hedge a funded long. The correction socializes
/// the unmatched dust across makers.
contract ResidueFundingTest is Base {
    /// @dev One USDC per perp atom per day, so a few atoms of residue settle far above rounding dust.
    int88 internal constant RATE = 1e24;
    uint256 internal constant CHURN_ROUNDS = 16;
    int128 internal constant CHURN_LIQUIDITY = int128(MAKER_1_LIQUIDITY / 10);
    uint128 internal constant SLIVER = 1000;
    uint128 internal constant ATTACKER_MARGIN = 200e6;

    SettableFunding internal fundingModule;
    SettableMarginRatios internal marginRatiosModule;
    uint256 internal attackerId;

    function setUp() public override {
        super.setUp();
        fundingModule = new SettableFunding();
        marginRatiosModule = new SettableMarginRatios();
        Modules memory m = modules;
        m.funding = fundingModule;
        m.marginRatios = marginRatiosModule;
        perp = createPerp(m);

        openMaker2();

        attackerId = openMaker(
            OpenMakerParams({
                holder: users.attacker,
                margin: ATTACKER_MARGIN,
                tickLower: MAKER_1_TICK_LOWER,
                tickUpper: MAKER_1_TICK_UPPER,
                liquidity: MAKER_1_LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.startPrank(users.attacker);
        for (uint256 i; i < CHURN_ROUNDS; ++i) {
            _adjustMaker(CHURN_LIQUIDITY);
            _adjustMaker(-CHURN_LIQUIDITY);
        }
        vm.stopPrank();
    }

    function test_churnKeepsResidueOnFundingBase() public view {
        _assertBaseCarriesResidue();
    }

    function test_convertedResiduePaysFunding() public {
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
        assertEq(residue, uint128(uint256(int256(-longFunding) / 1e6)), "hedge size drifted from the residue");
    }

    /// @dev Keeping a sliver of liquidity must not leave the rounding gap off the funding base.
    function test_makerResidueIsOnTheFundingBase() public {
        vm.prank(users.attacker);
        _adjustMaker(-int128(MAKER_1_LIQUIDITY - SLIVER));
        assertEq(perp.makerDetails(attackerId).liquidity, SLIVER, "position must remain a maker");
        _assertBaseCarriesResidue();
        assertLt(perp.positions(attackerId).delta.amount0(), 0, "churn left no short balance");
    }

    /// @dev A credit on the dust short is a real funding payment, billed to makers through the correction.
    function test_positiveFundingCreditsResidueThroughMakers() public {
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

    /// @dev Liquidation converts on the same funding path as a voluntary full removal. The liq ratio is raised above
    /// the position's posted margin so the full removal is eligible without a price path.
    function test_liquidationConversionKeepsResidueOnFundingBase() public {
        marginRatiosModule.setMakerMarginRatios(16e6, 12e6, 1e6);

        vm.prank(users.liquidator);
        perp.liquidateMaker(attackerId, users.liquidationFeeRecipient, MAKER_1_LIQUIDITY);

        assertEq(perp.makerDetails(attackerId).liquidity, 0, "liquidation did not convert");
        _assertBaseCarriesResidue();
        assertLt(perp.positions(attackerId).delta.amount0(), 0, "liquidation left no short residue");
    }

    function _hedgeConvertedResidue() internal returns (uint256 longId, uint128 residue) {
        residue = _convertedResidue();
        longId = openTaker(
            OpenTakerParams({
                holder: users.attacker,
                margin: 10e6,
                perpDelta: int256(uint256(residue)),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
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

    function _adjustMaker(int128 liquidityDelta) internal {
        perp.adjustMaker(
            AdjustMakerParams({
                posId: attackerId,
                marginDelta: 0,
                liquidityDelta: liquidityDelta,
                amt0Limit: liquidityDelta > 0 ? MAX_AMT0_IN : 0,
                amt1Limit: liquidityDelta > 0 ? MAX_AMT1_IN : 0,
                deadline: EXPIRE_AFTER
            })
        );
    }
}
