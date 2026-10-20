// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

/// @dev End-to-end payout routing through real market flows: every external USDC payout either consumes the
/// market's instant bucket or escrows in its controller, while position/liquidation state changes always
/// complete. Markets with the default (unlimited) configuration behave exactly as before.
contract WithdrawalFlowsTest is Base {
    using SafeTransferLib for address;

    uint128 internal constant CAPACITY = 50e6;

    WithdrawalController internal controller;

    function setUp() public override {
        super.setUp();

        perp = createPerp(
            modules, WithdrawalConfig({capacity: CAPACITY, refillPerSecond: 0, challengeWindow: CHALLENGE_WINDOW})
        );
        controller = WithdrawalController(perp.withdrawalController());

        openMaker1();
        openTaker1();
    }

    function disableInstant() internal {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
    }

    function withdrawTakerMargin(int128 marginDelta) internal {
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, marginDelta));
    }

    /* INSTANT PATH */

    function test_withdrawal_InstantWithinCapacity() public {
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        withdrawTakerMargin(-1e6);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore + 1e6, "instant payout wires immediately");
        (, uint128 available,,) = controller.rateLimit();
        assertEq(available, CAPACITY - 1e6, "instant payout consumed bucket capacity");
    }

    function test_defaultConfiguredMarket_BehavesAsBefore() public {
        // a market created without tightened defaults has an effectively unlimited instant path
        Perp openPerp = createPerp(modules);

        uint256 posId = openMaker(openPerp, maker1Params());

        uint256 balanceBefore = USDC.balanceOf(users.maker1);
        vm.prank(users.maker1);
        openPerp.adjustMaker(makerMarginParams(posId, -1e6));
        assertEq(USDC.balanceOf(users.maker1), balanceBefore + 1e6, "unlimited bucket pays out instantly");
    }

    /* QUEUED PATH */

    function test_withdrawal_QueuesWhenBucketEmpty() public {
        disableInstant();
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;

        withdrawTakerMargin(-1e6);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore, "no instant payout");
        assertEq(USDC.balanceOf(address(controller)), 1e6, "escrow holds the payout");
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore - 1e6, "escrow left margin accounting");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertEq(currentAmount, 1e6);
        assertEq(recipient, users.taker1);

        skip(CHALLENGE_WINDOW);
        controller.release(1);
        assertEq(USDC.balanceOf(users.taker1), balanceBefore + 1e6, "matured claim releases in full");
    }

    function test_fullClose_StateCompletesWhilePayoutQueues() public {
        disableInstant();
        int256 closeDelta = -position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posIds.taker1,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        assertEq(perp.positionOwner(posIds.taker1), address(0), "close completed despite empty bucket");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertGt(currentAmount, 0, "close equity escrowed");
        assertEq(recipient, users.taker1);
    }

    function test_liquidation_StateCompletesWhilePayoutsQueue() public {
        disableInstant();
        moveIndexAndSettle(perp, INITIAL_INDEX * 14 / 25, 1 days);

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        assertEq(perp.positionOwner(posIds.taker1), address(0), "empty bucket cannot block liquidation");
        // owner equity (if any) and the liquidation fee both escrowed as separate claims
        uint256 claimCount = controller.nextClaimId() - 1;
        assertGt(claimCount, 0, "liquidation payouts escrowed");
        (,, address feeClaimRecipient,,,) = controller.claims(claimCount);
        assertEq(feeClaimRecipient, users.liquidationFeeRecipient, "liquidation fee claim to the fee recipient");
    }

    function test_feeCollection_RoutesThroughController() public {
        uint256 balanceBefore = USDC.balanceOf(users.feeRecipient);
        disableInstant();
        uint80 creatorFees = perp.feeFund().creatorFees;
        assertGt(creatorFees, 0, "taker open accrued creator fees");

        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), balanceBefore, "fee payout queued, not instant");
        assertEq(perp.feeFund().creatorFees, 0, "fee bucket cleared immediately");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertEq(currentAmount, creatorFees);
        assertEq(recipient, users.feeRecipient);

        skip(CHALLENGE_WINDOW);
        controller.release(1);
        assertEq(USDC.balanceOf(users.feeRecipient), balanceBefore + creatorFees);
    }

    /* GOVERNANCE VIA THE REAL TIMELOCK */

    /// @dev End-to-end through OpenZeppelin's TimelockController acting as the market governor: the delay is
    /// enforced, execution is permissionless once matured, and the resulting call satisfies onlyGovernor.
    function test_loosening_ExecutesThroughRealTimelock() public {
        assertEq(perp.governor(), address(marketGovernor), "market was created with its own governor");

        vm.prank(users.perpOwner);
        controller.pauseReleases();
        assertTrue(controller.releasesPaused());

        bytes memory data = abi.encodeCall(WithdrawalController.unpauseReleases, ());
        bytes32 salt = keccak256("unpause-releases");
        vm.prank(timelockProposer);
        marketGovernor.schedule(address(controller), 0, data, bytes32(0), salt, TIMELOCK_DELAY);

        vm.expectRevert(); // operation is not ready before the delay elapses
        marketGovernor.execute(address(controller), 0, data, bytes32(0), salt);

        skip(TIMELOCK_DELAY);
        vm.prank(makeAddr("RANDOM_EXECUTOR")); // open executor role
        marketGovernor.execute(address(controller), 0, data, bytes32(0), salt);
        assertFalse(controller.releasesPaused(), "governance reopened releases");
    }

    /// @dev The same path for a bucket raise, via the shared helper.
    function test_setRateLimit_RaisesThroughRealTimelock() public {
        executeViaGovernor(address(controller), abi.encodeCall(WithdrawalController.setRateLimit, (500e6, 1e6)));
        (uint128 capacity,, uint128 refill,) = controller.rateLimit();
        assertEq(capacity, 500e6);
        assertEq(refill, 1e6);
    }

    /* GUARDIAN ADJUSTMENT & ROTATION */

    function test_setWithdrawalController_Reverts_NotGovernor() public {
        // the owner restricts, the governor rotates
        expectRevert_NotGovernor(abi.encodeCall(Perp.setWithdrawalController, (address(1))));
    }

    /// @dev A reduced claim's removed amount goes to the current market owner, who routes it to the affected
    /// users or a distributor - it is deliberately not socialized into the market automatically.
    function test_reduceClaim_PaysRemovedAmountToMarketOwner() public {
        disableInstant();
        withdrawTakerMargin(-2e6);

        uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
        uint80 insuranceBefore = perp.feeFund().insurance;
        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 1e6, bytes32("evidence"));
        vm.stopPrank();

        assertEq(USDC.balanceOf(users.perpOwner), ownerBefore + 1e6, "removed amount paid to the market owner");
        assertEq(perp.feeFund().insurance, insuranceBefore, "not auto-socialized into insurance");
        (, uint128 currentAmount,,,,) = controller.claims(1);
        assertEq(currentAmount, 1e6);
    }

    /// @dev Controller rotation: new payouts route through the replacement, while the old controller keeps
    /// custody of its pending claims and stays releasable - no claim migration.
    function test_setWithdrawalController_RotatesWithoutMigratingClaims() public {
        disableInstant();
        withdrawTakerMargin(-1e6); // claim 1 escrowed in the original controller
        WithdrawalController oldController = controller;

        WithdrawalController fresh = new WithdrawalController();
        fresh.initialize(
            address(perp), WithdrawalConfig({capacity: CAPACITY, refillPerSecond: 0, challengeWindow: CHALLENGE_WINDOW})
        );
        vm.prank(address(marketGovernor));
        perp.setWithdrawalController(address(fresh));

        assertEq(perp.withdrawalController(), address(fresh));
        withdrawTakerMargin(-1e6); // new payout consumes the NEW controller's bucket
        (, uint128 available,,) = fresh.rateLimit();
        assertEq(available, CAPACITY - 1e6, "new payouts route through the replacement");

        // the old claim is untouched and still releasable from the old controller
        skip(CHALLENGE_WINDOW);
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        oldController.release(1);
        assertEq(USDC.balanceOf(users.taker1), balanceBefore + 1e6, "old claims release from the old controller");
    }

    function test_setGovernor_HandsOffDelayedAuthority() public {
        address newGovernor = makeAddr("NEW_GOVERNOR");
        vm.prank(address(marketGovernor));
        perp.setGovernor(newGovernor);

        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.unpauseReleases();

        vm.prank(users.perpOwner);
        controller.pauseReleases();
        vm.prank(newGovernor);
        controller.unpauseReleases();
        assertFalse(controller.releasesPaused());
    }

    /* ISOLATION */

    function test_marketIsolation_IndependentBucketsAndClaims() public {
        Perp perpB = createPerp(modules);
        WithdrawalController controllerB = WithdrawalController(perpB.withdrawalController());

        uint256 posB = openMaker(perpB, maker1Params());

        // drain market A's instant capacity entirely
        disableInstant();
        withdrawTakerMargin(-1e6); // queues in A

        // market B still pays instantly from its own untouched bucket
        uint256 balanceBefore = USDC.balanceOf(users.maker1);
        vm.prank(users.maker1);
        perpB.adjustMaker(makerMarginParams(posB, -1e6));
        assertEq(USDC.balanceOf(users.maker1), balanceBefore + 1e6, "market B unaffected by market A's state");
        assertEq(controllerB.nextClaimId(), 1, "no claims created in market B");
        assertEq(USDC.balanceOf(address(controllerB)), 0);

        // market A's perp cannot use market B's controller
        vm.prank(address(perp));
        vm.expectRevert(Errors.NotPerp.selector);
        controllerB.requestPayout(users.taker1, 1);
    }

    function test_guardian_CanRedirectAnyPayoutToMarketOwner() public {
        uint256 takerBefore = USDC.balanceOf(users.taker1);
        vm.prank(users.perpOwner);
        controller.pauseReleases();
        uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
        uint256 claimId = controller.nextClaimId();

        withdrawTakerMargin(-2e6);
        assertEq(USDC.balanceOf(users.taker1), takerBefore, "honest withdrawal is escrowed");

        vm.startPrank(users.perpOwner);
        controller.pauseClaim(claimId);
        controller.reduceClaim(claimId, 0, bytes32(0));
        vm.stopPrank();

        assertEq(USDC.balanceOf(users.perpOwner) - ownerBefore, 2e6, "owner receives the user's withdrawal");
        (,,,, ClaimStatus status,) = controller.claims(claimId);
        assertEq(uint8(status), uint8(ClaimStatus.Cancelled));
    }

    function test_bogusClaim_EscrowsPerpLiquidityAndReductionPaysOwner() public {
        uint256 taker1Before = USDC.balanceOf(users.taker1);
        uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
        uint256 honestPosId = openTaker(taker2Params());
        uint256 taker2Before = USDC.balanceOf(users.taker2);

        uint128 stolen = uint128(USDC.balanceOf(address(perp)));
        simulateMarginCreditBug(posIds.taker1, stolen);
        withdrawTakerMargin(-int128(stolen));
        assertEq(USDC.balanceOf(users.taker1), taker1Before, "above capacity: nothing paid instantly");
        assertEq(USDC.balanceOf(address(controller)), stolen, "bogus claim escrowed");
        assertEq(USDC.balanceOf(address(perp)), 0, "perp liquidity moved into escrow");

        vm.prank(users.taker2);
        vm.expectRevert();
        perp.adjustTaker(honestWithdrawal(honestPosId));

        uint256 claimId = controller.nextClaimId() - 1;
        vm.startPrank(users.perpOwner);
        controller.pauseClaim(claimId);
        controller.reduceClaim(claimId, 0, bytes32("exploit"));
        vm.stopPrank();
        assertEq(USDC.balanceOf(users.perpOwner), ownerBefore + stolen, "recovered funds go to the owner");
        assertEq(USDC.balanceOf(address(perp)), 0, "nothing returns to the perp");

        vm.prank(users.taker2);
        vm.expectRevert();
        perp.adjustTaker(honestWithdrawal(honestPosId));

        vm.prank(users.perpOwner);
        USDC.safeTransfer(address(perp), stolen);
        vm.prank(users.taker2);
        perp.adjustTaker(honestWithdrawal(honestPosId));
        assertEq(
            USDC.balanceOf(users.taker2),
            taker2Before + 1e6,
            "honest withdrawal works once the owner returns funds by hand"
        );
    }

    function honestWithdrawal(uint256 posId) internal pure returns (AdjustTakerParams memory) {
        return takerMarginParams(posId, -1e6);
    }

    /// @dev _s is the last state variable and starts at slot 7; positions is PerpStorage slot 6, solvencyState 11.
    function simulateMarginCreditBug(uint256 posId, uint128 amount) internal {
        uint256 base = 7;
        bytes32 marginSlot = bytes32(uint256(keccak256(abi.encode(posId, base + 6))) + 1);
        uint128 margin = uint128(uint256(vm.load(address(perp), marginSlot)));
        vm.store(address(perp), marginSlot, bytes32(uint256(margin + amount)));
        bytes32 solvencySlot = bytes32(base + 11);
        uint256 solvency = uint256(vm.load(address(perp), solvencySlot));
        uint128 totalMargin = uint128(solvency >> 128);
        vm.store(address(perp), solvencySlot, bytes32((uint256(totalMargin + amount) << 128) | uint128(solvency)));
        assertEq(perp.positions(posId).margin, margin + amount);
        assertEq(perp.solvencyState().totalMargin, totalMargin + amount);
    }
}
