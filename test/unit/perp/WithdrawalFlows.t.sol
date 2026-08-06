// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {WithdrawalController} from "../../../src/WithdrawalController.sol";
import {IWithdrawalController} from "../../../src/interfaces/IWithdrawalController.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @dev End-to-end payout routing through real market flows: every external USDC payout either consumes the
/// market's instant bucket or escrows in its controller, while position/liquidation state changes always
/// complete. Markets with the default (unlimited) configuration behave exactly as before.
contract WithdrawalFlowsTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    uint128 internal constant CAPACITY = 50e6;
    uint48 internal constant WINDOW = 1 days;
    uint256 internal constant CONTROLLER_TIMELOCK = 2 days;

    Perp public perp;
    WithdrawalController public controller;
    uint256 public makerPosId;
    uint256 public takerPosId;

    address internal GUARDIAN = makeAddr("GUARDIAN");

    function setUp() public override {
        super.setUp();

        vm.startPrank(CORE_OWNER);
        PERP_FACTORY.setControllerDefaults(CAPACITY, 0, WINDOW, CONTROLLER_TIMELOCK);
        PERP_FACTORY.setControllerRoles(CORE_OWNER, GUARDIAN);
        vm.stopPrank();

        perp = Perp(PERP_FACTORY.createPerp(PERP_OWNER, modules, EMA_WINDOW, PERP_SALT));
        controller = WithdrawalController(perp.WITHDRAWAL_CONTROLLER());

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function disableInstant() internal {
        vm.prank(GUARDIAN);
        controller.disableInstant();
    }

    function withdrawTakerMargin(int128 marginDelta) internal {
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(AdjustTakerParams({posId: takerPosId, marginDelta: marginDelta, perpDelta: 0, amt1Limit: 0}));
    }

    /* INSTANT PATH */

    function test_withdrawal_InstantWithinCapacity() public {
        uint256 balanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        withdrawTakerMargin(-1e6);

        assertEq(USDC.balanceOf(TAKER_1_HOLDER), balanceBefore + 1e6, "instant payout wires immediately");
        (, uint128 available,,) = controller.rateLimit();
        assertEq(available, CAPACITY - 1e6, "instant payout consumed bucket capacity");
    }

    function test_defaultConfiguredMarket_BehavesAsBefore() public {
        // a market created without tightened defaults has an effectively unlimited instant path
        vm.startPrank(CORE_OWNER);
        PERP_FACTORY.setControllerDefaults(type(uint128).max, type(uint128).max, 0, CONTROLLER_TIMELOCK);
        vm.stopPrank();
        Perp openPerp = Perp(PERP_FACTORY.createPerp(PERP_OWNER, modules, EMA_WINDOW, bytes32("open-market")));

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(openPerp), MAKER_1_MARGIN);
        uint256 posId = openPerp.openMaker(maker1Params);
        vm.stopPrank();

        uint256 balanceBefore = USDC.balanceOf(MAKER_1_HOLDER);
        vm.prank(MAKER_1_HOLDER);
        openPerp.adjustMaker(
            AdjustMakerParams({posId: posId, marginDelta: -1e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), balanceBefore + 1e6, "unlimited bucket pays out instantly");
    }

    /* QUEUED PATH */

    function test_withdrawal_QueuesWhenBucketEmpty() public {
        disableInstant();
        uint256 balanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;

        withdrawTakerMargin(-1e6);

        assertEq(USDC.balanceOf(TAKER_1_HOLDER), balanceBefore, "no instant payout");
        assertEq(USDC.balanceOf(address(controller)), 1e6, "escrow holds the payout");
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore - 1e6, "escrow left margin accounting");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertEq(currentAmount, 1e6);
        assertEq(recipient, TAKER_1_HOLDER);

        skip(WINDOW);
        controller.release(1);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), balanceBefore + 1e6, "matured claim releases in full");
    }

    function test_fullClose_StateCompletesWhilePayoutQueues() public {
        disableInstant();
        int256 closeDelta = -position(perp, takerPosId).delta.amount0();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({posId: takerPosId, marginDelta: 0, perpDelta: closeDelta, amt1Limit: MIN_AMT1_OUT})
        );

        assertEq(perp.positionOwner(takerPosId), address(0), "close completed despite empty bucket");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertGt(currentAmount, 0, "close equity escrowed");
        assertEq(recipient, TAKER_1_HOLDER);
    }

    function test_liquidation_StateCompletesWhilePayoutsQueue() public {
        disableInstant();
        updateBeacon(INITIAL_INDEX * 14 / 25);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();

        uint128 perpAmount = int256(position(perp, takerPosId).delta.amount0()).abs().toUint128();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);

        assertEq(perp.positionOwner(takerPosId), address(0), "empty bucket cannot block liquidation");
        // owner equity (if any) and the liquidation fee both escrowed as separate claims
        uint256 claimCount = controller.nextClaimId() - 1;
        assertGt(claimCount, 0, "liquidation payouts escrowed");
        (,, address feeClaimRecipient,,,) = controller.claims(claimCount);
        assertEq(feeClaimRecipient, LIQUIDATION_FEE_RECIPIENT, "liquidation fee claim to the fee recipient");
    }

    function test_feeCollection_RoutesThroughController() public {
        disableInstant();
        uint80 creatorFees = perp.feeFund().creatorFees;
        assertGt(creatorFees, 0, "taker open accrued creator fees");

        address feeSink = makeAddr("FEE_SINK");
        vm.prank(PERP_OWNER);
        perp.collectCreatorFees(feeSink);

        assertEq(USDC.balanceOf(feeSink), 0, "fee payout queued, not instant");
        assertEq(perp.feeFund().creatorFees, 0, "fee bucket cleared immediately");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertEq(currentAmount, creatorFees);
        assertEq(recipient, feeSink);

        skip(WINDOW);
        controller.release(1);
        assertEq(USDC.balanceOf(feeSink), creatorFees);
    }

    /* GUARDIAN RECOVERY */

    function test_reduceClaim_RecoversIntoMarketInsurance() public {
        disableInstant();
        withdrawTakerMargin(-2e6);

        uint80 insuranceBefore = perp.feeFund().insurance;
        vm.startPrank(GUARDIAN);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 1e6, bytes32("evidence"));
        vm.stopPrank();

        assertEq(perp.feeFund().insurance, insuranceBefore + 1e6, "reduced amount re-absorbed as insurance");
        (, uint128 currentAmount,,,,) = controller.claims(1);
        assertEq(currentAmount, 1e6);
    }

    function test_absorbRecovery_Reverts_NotController() public {
        vm.expectRevert(NotController.selector);
        perp.absorbRecovery(1e6);
    }

    /* ISOLATION */

    function test_marketIsolation_IndependentBucketsAndClaims() public {
        Perp perpB = Perp(PERP_FACTORY.createPerp(PERP_OWNER, modules, EMA_WINDOW, bytes32("market-b")));
        WithdrawalController controllerB = WithdrawalController(perpB.WITHDRAWAL_CONTROLLER());

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perpB), MAKER_1_MARGIN);
        uint256 posB = perpB.openMaker(maker1Params);
        vm.stopPrank();

        // drain market A's instant capacity entirely
        disableInstant();
        withdrawTakerMargin(-1e6); // queues in A

        // market B still pays instantly from its own untouched bucket
        uint256 balanceBefore = USDC.balanceOf(MAKER_1_HOLDER);
        vm.prank(MAKER_1_HOLDER);
        perpB.adjustMaker(
            AdjustMakerParams({posId: posB, marginDelta: -1e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), balanceBefore + 1e6, "market B unaffected by market A's state");
        assertEq(controllerB.nextClaimId(), 1, "no claims created in market B");
        assertEq(USDC.balanceOf(address(controllerB)), 0);

        // market A's perp cannot use market B's controller
        vm.prank(address(perp));
        vm.expectRevert(NotPerp.selector);
        controllerB.requestPayout(TAKER_1_HOLDER, 1);
    }
}
