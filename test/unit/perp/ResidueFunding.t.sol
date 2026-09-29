// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {INT_Q96, USDC} from "src/libraries/Constants.sol";
import {AdjustMakerParams, Modules, OpenMakerParams, OpenTakerParams, Position} from "src/libraries/Structs.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {SettableFunding} from "../../utils/PerpTestModules.sol";

/// @dev Regression for issue #364. V4 rounds each liquidity change against the maker, so churn at a fixed price
/// leaves a raw short residue that the fractional funding base never records. The residue must pay the funding it
/// owes, as a maker or after conversion, and must never be credited.
contract ResidueFundingTest is Base {
    using SafeTransferLib for address;

    /// @dev One USDC per perp atom per day, so a few atoms of residue settle far above rounding dust.
    int88 internal constant RATE = 1e24;
    uint256 internal constant CHURN_ROUNDS = 16;
    int128 internal constant CHURN_LIQUIDITY = int128(MAKER_1_LIQUIDITY / 10);
    uint128 internal constant SLIVER = 1000;
    uint128 internal constant ATTACKER_MARGIN = 200e6;

    address internal immutable ATTACKER = makeAddr("residue-attacker");

    Perp internal perp;
    SettableFunding internal fundingModule;
    uint256 internal honestMakerId;
    uint256 internal attackerId;

    function setUp() public override {
        super.setUp();
        fundingModule = new SettableFunding();
        Modules memory m = modules;
        m.funding = fundingModule;
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        honestMakerId = perp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, ATTACKER, 1_000e6);
        vm.startPrank(ATTACKER);
        USDC.safeApprove(address(perp), type(uint256).max);
        attackerId = perp.openMaker(
            OpenMakerParams({
                holder: ATTACKER,
                margin: ATTACKER_MARGIN,
                tickLower: MAKER_1_TICK_LOWER,
                tickUpper: MAKER_1_TICK_UPPER,
                liquidity: MAKER_1_LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        for (uint256 i; i < CHURN_ROUNDS; ++i) {
            _adjustMaker(CHURN_LIQUIDITY);
            _adjustMaker(-CHURN_LIQUIDITY);
        }
        vm.stopPrank();
    }

    function test_convertedResiduePaysFunding() public {
        vm.prank(ATTACKER);
        _adjustMaker(-int128(MAKER_1_LIQUIDITY));

        _assertResidueCannotHedgeLong(_convertedResidue());
    }

    /// @dev Keeping a sliver of liquidity must not keep the residue out of funding either.
    function test_makerResiduePaysFunding() public {
        vm.prank(ATTACKER);
        _adjustMaker(-int128(MAKER_1_LIQUIDITY - SLIVER));
        assertEq(perp.makerDetails(attackerId).liquidity, SLIVER, "position must remain a maker");

        Position memory pos = perp.positions(attackerId);
        int256 residueX96 = int256(pos.delta.amount0()) * INT_Q96 - pos.fundingBaseX96;
        assertLt(residueX96, -INT_Q96, "churn left no residue");
        _assertResidueCannotHedgeLong(uint128(uint256(-residueX96) >> 96));
    }

    /// @dev Crediting the residue would pay it out of the makers' funding correction.
    function test_residueIsNeverCredited() public {
        vm.prank(ATTACKER);
        _adjustMaker(-int128(MAKER_1_LIQUIDITY));
        _convertedResidue();

        _accrueOneDay(RATE);

        assertGe(perp.previewPosition(attackerId).pendingFunding, 0, "rounding residue was credited funding");
        assertLe(perp.previewPosition(honestMakerId).pendingFunding, 1, "honest maker funded the residue");
    }

    /// @dev Pairs the residue with an equal funded long under negative funding: the pair is delta-neutral, so it
    /// must not net-receive funding.
    function _assertResidueCannotHedgeLong(uint128 residue) internal {
        vm.prank(ATTACKER);
        uint256 longId = perp.openTaker(
            OpenTakerParams({
                holder: ATTACKER,
                margin: 10e6,
                perpDelta: int256(uint256(residue)),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );

        _accrueOneDay(-RATE);

        int256 longFunding = perp.previewPosition(longId).pendingFunding;
        assertLt(longFunding, 0, "long received no funding");
        assertGe(perp.previewPosition(attackerId).pendingFunding + longFunding, 0, "residue hedged a funded long");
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
