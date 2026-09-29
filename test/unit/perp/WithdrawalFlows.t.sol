// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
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

    Perp public perp;
    WithdrawalController public controller;
    uint256 public takerPosId;

    function setUp() public override {
        super.setUp();

        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                PERP_SALT,
                WithdrawalConfig({capacity: CAPACITY, refillPerSecond: 0, challengeWindow: WINDOW})
            )
        );
        controller = WithdrawalController(perp.withdrawalController());

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function disableInstant() internal {
        vm.prank(PERP_OWNER);
        controller.lowerRateLimit(0, 0);
    }

    function withdrawTakerMargin(int128 marginDelta) internal {
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: marginDelta,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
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
        Perp openPerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("open-market"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(openPerp), MAKER_1_MARGIN);
        uint256 posId = openPerp.openMaker(maker1Params);
        vm.stopPrank();

        uint256 balanceBefore = USDC.balanceOf(MAKER_1_HOLDER);
        vm.prank(MAKER_1_HOLDER);
        openPerp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: -1e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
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
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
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

    /* GOVERNANCE VIA THE REAL TIMELOCK */

    /// @dev End-to-end through OpenZeppelin's TimelockController acting as the market governor: the delay is
    /// enforced, execution is permissionless once matured, and the resulting call satisfies onlyGovernor.
    function test_loosening_ExecutesThroughRealTimelock() public {
        assertEq(perp.governor(), address(marketGovernor), "market was created with its own governor");

        vm.prank(PERP_OWNER);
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

    /// @dev A reduced claim's removed amount goes to the current market owner, who routes it to the affected
    /// users or a distributor - it is deliberately not socialized into the market automatically.
    function test_reduceClaim_PaysRemovedAmountToMarketOwner() public {
        disableInstant();
        withdrawTakerMargin(-2e6);

        uint256 ownerBefore = USDC.balanceOf(PERP_OWNER);
        uint80 insuranceBefore = perp.feeFund().insurance;
        vm.startPrank(PERP_OWNER);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 1e6, bytes32("evidence"));
        vm.stopPrank();

        assertEq(USDC.balanceOf(PERP_OWNER), ownerBefore + 1e6, "removed amount paid to the market owner");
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
            address(perp), WithdrawalConfig({capacity: CAPACITY, refillPerSecond: 0, challengeWindow: WINDOW})
        );
        vm.prank(address(marketGovernor));
        perp.setWithdrawalController(address(fresh));

        assertEq(perp.withdrawalController(), address(fresh));
        withdrawTakerMargin(-1e6); // new payout consumes the NEW controller's bucket
        (, uint128 available,,) = fresh.rateLimit();
        assertEq(available, CAPACITY - 1e6, "new payouts route through the replacement");

        // the old claim is untouched and still releasable from the old controller
        skip(WINDOW);
        uint256 balanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        oldController.release(1);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), balanceBefore + 1e6, "old claims release from the old controller");
    }

    function test_setWithdrawalController_Reverts_NotGovernor() public {
        vm.prank(PERP_OWNER); // the owner restricts, the governor rotates
        vm.expectRevert(Errors.NotGovernor.selector);
        perp.setWithdrawalController(address(1));
    }

    function test_setGovernor_HandsOffDelayedAuthority() public {
        address newGovernor = makeAddr("NEW_GOVERNOR");
        vm.prank(address(marketGovernor));
        perp.setGovernor(newGovernor);

        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.unpauseReleases();

        vm.prank(PERP_OWNER);
        controller.pauseReleases();
        vm.prank(newGovernor);
        controller.unpauseReleases();
        assertFalse(controller.releasesPaused());
    }

    /* ISOLATION */

    function test_marketIsolation_IndependentBucketsAndClaims() public {
        Perp perpB = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("market-b"),
                openWithdrawalConfig()
            )
        );
        WithdrawalController controllerB = WithdrawalController(perpB.withdrawalController());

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
            AdjustMakerParams({
                posId: posB, marginDelta: -1e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );
        assertEq(USDC.balanceOf(MAKER_1_HOLDER), balanceBefore + 1e6, "market B unaffected by market A's state");
        assertEq(controllerB.nextClaimId(), 1, "no claims created in market B");
        assertEq(USDC.balanceOf(address(controllerB)), 0);

        // market A's perp cannot use market B's controller
        vm.prank(address(perp));
        vm.expectRevert(Errors.NotPerp.selector);
        controllerB.requestPayout(TAKER_1_HOLDER, 1);
    }

    function test_guardian_CanRedirectAnyPayoutToMarketOwner() public {
        vm.prank(PERP_OWNER);
        controller.pauseReleases();
        uint256 ownerBefore = USDC.balanceOf(PERP_OWNER);
        uint256 claimId = controller.nextClaimId();

        withdrawTakerMargin(-2e6);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), 0, "honest withdrawal is escrowed");

        vm.startPrank(PERP_OWNER);
        controller.pauseClaim(claimId);
        controller.reduceClaim(claimId, 0, bytes32(0));
        vm.stopPrank();

        assertEq(USDC.balanceOf(PERP_OWNER) - ownerBefore, 2e6, "owner receives the user's withdrawal");
        (,,,, ClaimStatus status,) = controller.claims(claimId);
        assertEq(uint8(status), uint8(ClaimStatus.Cancelled));
    }

    function test_bogusClaim_EscrowsPerpLiquidityAndReductionPaysOwner() public {
        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        uint256 honestPosId = perp.openTaker(taker2Params);
        vm.stopPrank();

        uint128 stolen = uint128(USDC.balanceOf(address(perp)));
        simulateMarginCreditBug(takerPosId, stolen);
        withdrawTakerMargin(-int128(stolen));
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), 0, "above capacity: nothing paid instantly");
        assertEq(USDC.balanceOf(address(controller)), stolen, "bogus claim escrowed");
        assertEq(USDC.balanceOf(address(perp)), 0, "perp liquidity moved into escrow");

        vm.prank(TAKER_2_HOLDER);
        vm.expectRevert();
        perp.adjustTaker(honestWithdrawal(honestPosId));

        uint256 claimId = controller.nextClaimId() - 1;
        vm.startPrank(PERP_OWNER);
        controller.pauseClaim(claimId);
        controller.reduceClaim(claimId, 0, bytes32("exploit"));
        vm.stopPrank();
        assertEq(USDC.balanceOf(PERP_OWNER), stolen, "recovered funds go to the owner");
        assertEq(USDC.balanceOf(address(perp)), 0, "nothing returns to the perp");

        vm.prank(TAKER_2_HOLDER);
        vm.expectRevert();
        perp.adjustTaker(honestWithdrawal(honestPosId));

        vm.prank(PERP_OWNER);
        USDC.safeTransfer(address(perp), stolen);
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(honestWithdrawal(honestPosId));
        assertEq(USDC.balanceOf(TAKER_2_HOLDER), 1e6, "honest withdrawal works once the owner returns funds by hand");
    }

    function honestWithdrawal(uint256 posId) internal pure returns (AdjustTakerParams memory) {
        return AdjustTakerParams({
            posId: posId,
            marginDelta: -1e6,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
    }

    function simulateMarginCreditBug(uint256 posId, uint128 amount) internal {
        // Position slot 1 packs `owner` (low 160 bits) with `margin` (high 96 bits).
        bytes32 marginSlot = bytes32(uint256(keccak256(abi.encode(posId, uint256(6)))) + 1);
        uint256 word = uint256(vm.load(address(perp), marginSlot));
        uint96 margin = uint96(word >> 160);
        address owner = address(uint160(word));
        vm.store(address(perp), marginSlot, bytes32(uint256(uint160(owner)) | (uint256(margin + amount) << 160)));
        bytes32 solvencySlot = bytes32(uint256(11));
        uint256 solvency = uint256(vm.load(address(perp), solvencySlot));
        uint128 totalMargin = uint128(solvency >> 128);
        vm.store(address(perp), solvencySlot, bytes32((uint256(totalMargin + amount) << 128) | uint128(solvency)));
        assertEq(perp.positions(posId).margin, margin + amount);
        assertEq(perp.solvencyState().totalMargin, totalMargin + amount);
    }
}
