// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SettableMarginRatios} from "../../utils/PerpTestModules.sol";
import {Fees as ProductionFees} from "src/modules/Fees.sol";
import {Funding as ProductionFunding} from "src/modules/Funding.sol";
import {Pricing as ProductionPricing} from "src/modules/Pricing.sol";
import {PriceImpact as ProductionPriceImpact} from "src/modules/PriceImpact.sol";

/// @dev Economic regression for repair-path withdrawals: a taker solvent at the mark but insolvent once
/// fully closed through the pool must not trim exposure and withdraw. Under the old repair predicate that
/// combined reduction accepted a withdrawal and booked more insurance loss / bad debt than liquidating
/// immediately; the fix routes any withdrawal through the live initial-margin check instead.
/// Maker withdraw-with-reduction below initial is covered at the gate in AdjustmentGateTest.
contract RepairWithdrawalTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    address internal immutable OWNER = makeAddr("repairWithdrawOwner");

    Perp internal perp;
    uint256 internal makerNonce;

    function setUp() public override {
        super.setUp();
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenTrimAndWithdrawFromExecutionInsolvent() public {
        uint256 victimId = _openExecutionInsolventVictim();
        uint256 size = uint256(uint128(position(perp, victimId).delta.amount0()));
        PositionPreview memory pv = perp.previewPosition(victimId);
        assertTrue(pv.liquidatable, "victim is liquidatable");
        assertGt(pv.equity, 0, "victim is solvent at the mark");
        assertFalse(pv.meetsInitialMargin, "victim sits below live initial margin");

        uint256 snapshot = vm.snapshotState();
        int256 immediateLoss = _liquidationSystemLoss(victimId, size);
        vm.revertToState(snapshot);

        int256 trim = -int256(size / 10);
        // Exact USDC the old repair path extracted on this fixture (issue table: 0.663613). Larger probes
        // can fail `_healthNotWorse` even under that predicate, so this is the regression needle: it used
        // to succeed and raise system loss by at least the withdrawal versus `immediateLoss`.
        int128 withdrawAttempt = 663_613;
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(OWNER);
        perp.adjustTaker(AdjustTakerParams(victimId, -withdrawAttempt, trim, 0, type(uint256).max, true, EXPIRE_AFTER));

        uint256 withdrawn;
        uint256 balanceBefore = USDC.balanceOf(OWNER);
        for (uint256 attempt = uint256(pv.equity) / 10; attempt > 1000 && withdrawn == 0; attempt = attempt * 9 / 10) {
            vm.prank(OWNER);
            try perp.adjustTaker(
                AdjustTakerParams(victimId, -int128(int256(attempt)), trim, 0, type(uint256).max, true, EXPIRE_AFTER)
            ) {
                withdrawn = USDC.balanceOf(OWNER) - balanceBefore;
            } catch {}
        }
        assertEq(withdrawn, 0, "no trim-and-withdraw extracts margin below initial");

        // Immediate liquidation remains the path that closes the position; system loss matches the baseline.
        assertEq(
            _liquidationSystemLoss(victimId, size), immediateLoss, "blocked withdrawal leaves liquidation unchanged"
        );
    }

    /// @dev Drop in insurance minus bad debt from fully liquidating `amount` perps of the victim.
    function _liquidationSystemLoss(uint256 victimId, uint256 amount) internal returns (int256 loss) {
        int256 netBefore = int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt));
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(victimId, LIQUIDATION_FEE_RECIPIENT, uint128(amount));
        assertEq(perp.positionOwner(victimId), address(0), "victim fully liquidated");
        loss = netBefore - (int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt)));
    }

    /// @dev Deploy-style modules (2% band and clamp, deploy fees, 10/7/4% taker ratios). A 24-perp long is
    /// marked down to ~0.85% health at the mark: solvent there, but below the cost of closing through the pool.
    function _openExecutionInsolventVictim() internal returns (uint256 victimId) {
        SettableMarginRatios ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.1e6, 0.07e6, 0.04e6);
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.pricing = new ProductionPricing(address(this), 0.02e18);
        m.priceImpact = new ProductionPriceImpact(address(this), 0.02e18);
        m.funding = new ProductionFunding(address(this), 0.05e18, 1e18);
        m.fees = new ProductionFees(
            address(this),
            100,
            1000,
            ProductionFees.LpFeeConfig({
                startFee: 5000,
                targetFee: 100,
                liquidityDecay: 15000000,
                volatilityScaler: 200000,
                maxFeeMultiplier: 1500000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            5000
        );
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                m,
                EMA_WINDOW,
                LATENCY,
                "repairWithdrawRegression",
                openWithdrawalConfig()
            )
        );

        address maker = address(uint160(0xAE0000 + ++makerNonce));
        deal(USDC, maker, 10_000_000e6);
        vm.startPrank(maker);
        USDC.safeApprove(address(perp), type(uint256).max);
        perp.openMaker(
            OpenMakerParams(maker, 10_000_000e6, 36870, 40950, 2e10, type(uint256).max, type(uint256).max, EXPIRE_AFTER)
        );
        vm.stopPrank();

        victimId = _openTaker(OWNER, 150e6, 24e6);

        Position memory pos = position(perp, victimId);
        uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
        uint256 size = uint256(uint128(pos.delta.amount0()));
        updateBeacon((entryCost - pos.margin) * Q96 / (size * 9915 / 10000));

        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtMark = uint160(perp.previewPosition(victimId).markPrice.mulSqrt(Q96));
        _openTaker(
            address(uint160(0xAE0000 + ++makerNonce)),
            100_000e6,
            -int256(SqrtPriceMath.getAmount0Delta(sqrtMark, sqrtPrice, liquidity, false))
        );
    }

    function _openTaker(address holder, uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams(
                holder, margin, perpDelta, perpDelta > 0 ? type(uint256).max : 0, type(uint256).max, EXPIRE_AFTER
            )
        );
        vm.stopPrank();
    }
}
