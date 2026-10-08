// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {PerpGuardHook} from "src/PerpGuardHook.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {Errors} from "src/libraries/Errors.sol";
import {USDC} from "src/libraries/Constants.sol";
import {AdjustTakerParams} from "src/libraries/Structs.sol";
import {PerpV2, WrongUUIDImplementation} from "../../mocks/PerpV2.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC1967} from "@openzeppelin/contracts/interfaces/IERC1967.sol";

contract UpgradeTest is Base {
    using SafeTransferLib for address;

    Perp internal perp;
    Perp internal implementation;
    PerpV2 internal nextImplementation;
    // Cached so _initialize makes no external call before the one an expectRevert guards.
    PoolKey internal marketPoolKey;
    address internal marketController;

    function setUp() public override {
        super.setUp();
        implementation = Perp(PERP_FACTORY.perpImplementation());
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        marketPoolKey = perp.poolKey();
        marketController = perp.withdrawalController();
        nextImplementation = new PerpV2();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 IMPLEMENTATION LOCK
    //////////////////////////////////////////////////////////////////////////*/

    function test_implementation_IsLocked() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _initialize(implementation);

        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        implementation.upgradeToAndCall(address(nextImplementation), "");

        assertEq(implementation.owner(), address(0));
        assertEq(implementation.governor(), address(0));
    }

    function test_proxiableUUID() public {
        assertEq(implementation.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        perp.proxiableUUID();
    }

    function test_createPerp_ProxiesToFactoryImplementation() public view {
        assertEq(_implementation(address(perp)), address(implementation));
        assertEq(perp.owner(), PERP_OWNER);
        assertEq(perp.governor(), address(marketGovernor));
    }

    function test_initialize_Reverts_AlreadyInitialized() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _initialize(perp);
        assertEq(perp.owner(), PERP_OWNER);
    }

    function test_initialize_Reverts_NotAnERC1967Proxy() public {
        Perp clone = Perp(LibClone.clone(address(implementation)));
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        _initialize(clone);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   AUTHORIZATION
    //////////////////////////////////////////////////////////////////////////*/

    function test_upgradeToAndCall_OwnerUpgradesImmediately() public {
        vm.expectEmit(address(perp));
        emit IERC1967.Upgraded(address(nextImplementation));
        vm.prank(PERP_OWNER);
        perp.upgradeToAndCall(address(nextImplementation), abi.encodeCall(PerpV2.initializeV2, (42)));

        assertEq(_implementation(address(perp)), address(nextImplementation));
        assertEq(PerpV2(address(perp)).migrationValue(), 42);
    }

    function test_upgradeToAndCall_Reverts_NotOwner() public {
        vm.prank(address(marketGovernor));
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");

        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");

        assertEq(_implementation(address(perp)), address(implementation));
    }

    function test_upgradeToAndCall_FollowsOwnershipTransfer() public {
        vm.prank(PERP_OWNER);
        perp.transferOwnership(MAKER_1_HOLDER);

        vm.prank(PERP_OWNER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");

        vm.prank(MAKER_1_HOLDER);
        perp.upgradeToAndCall(address(nextImplementation), "");
        assertEq(_implementation(address(perp)), address(nextImplementation));
    }

    function test_abdicate_UpgradeToAndCall() public {
        vm.prank(address(marketGovernor));
        perp.abdicate(UUPSUpgradeable.upgradeToAndCall.selector);
        assertTrue(perp.abdicated(UUPSUpgradeable.upgradeToAndCall.selector));

        vm.prank(PERP_OWNER);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");
        assertEq(_implementation(address(perp)), address(implementation));
    }

    /*//////////////////////////////////////////////////////////////////////////
                               IMPLEMENTATION CHECKS
    //////////////////////////////////////////////////////////////////////////*/

    function test_upgradeToAndCall_Reverts_InvalidImplementation() public {
        address nonUUPS = address(ACCOUNTING_TOKEN_IMPL);
        address wrongUUID = address(new WrongUUIDImplementation());

        vm.startPrank(PERP_OWNER);
        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, nonUUPS));
        perp.upgradeToAndCall(nonUUPS, "");

        vm.expectRevert(
            abi.encodeWithSelector(UUPSUpgradeable.UUPSUnsupportedProxiableUUID.selector, bytes32(uint256(1)))
        );
        perp.upgradeToAndCall(wrongUUID, "");

        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, address(perp)));
        perp.upgradeToAndCall(address(perp), "");
        vm.stopPrank();

        assertEq(_implementation(address(perp)), address(implementation));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     MIGRATIONS
    //////////////////////////////////////////////////////////////////////////*/

    function test_upgradeToAndCall_FailedMigrationRevertsAtomically() public {
        uint256 tvlCapBefore = perp.tvlCap();

        vm.prank(PERP_OWNER);
        vm.expectRevert(PerpV2.MigrationFailed.selector);
        perp.upgradeToAndCall(address(nextImplementation), abi.encodeCall(PerpV2.initializeV2WithValidation, (0)));

        assertEq(_implementation(address(perp)), address(implementation));
        assertEq(perp.tvlCap(), tvlCapBefore);
    }

    function test_upgradeToAndCall_MigrationRunsOnce() public {
        vm.prank(PERP_OWNER);
        perp.upgradeToAndCall(address(nextImplementation), abi.encodeCall(PerpV2.initializeV2, (42)));
        assertEq(PerpV2(address(perp)).migrationValue(), 42);

        vm.prank(PERP_OWNER);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        PerpV2(address(perp)).initializeV2(43);
    }

    function test_upgradeToAndCall_PreservesMarketStateAndTrading() public {
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 makerId = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 takerId = perp.openTaker(taker1Params);
        vm.stopPrank();

        vm.prank(address(marketGovernor));
        perp.abdicate(IPerp.setWithdrawalController.selector);

        bytes32 stateBefore = _marketState(makerId, takerId);
        uint256 usdcBefore = USDC.balanceOf(address(perp));
        address controller = perp.withdrawalController();

        vm.prank(PERP_OWNER);
        perp.upgradeToAndCall(address(nextImplementation), abi.encodeCall(PerpV2.initializeV2, (42)));

        assertEq(_implementation(address(perp)), address(nextImplementation));
        assertEq(_marketState(makerId, takerId), stateBefore, "market state changed during upgrade");
        assertEq(USDC.balanceOf(address(perp)), usdcBefore);
        assertEq(PerpV2(address(perp)).migrationValue(), 42);
        assertTrue(perp.abdicated(IPerp.setWithdrawalController.selector));
        assertEq(WithdrawalController(controller).perp(), address(perp));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.poolId()), address(perp));

        // Trading continues on the upgraded market: the taker closes and is paid through the controller.
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerId,
                marginDelta: 0,
                perpDelta: -TAKER_1_PERP_DELTA,
                amt1Limit: 0,
                maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertGt(USDC.balanceOf(TAKER_1_HOLDER), 0, "upgraded market cannot pay out");
        assertEq(perp.positionOwner(takerId), address(0));
        assertEq(perp.openInterest().long, 0);
        assertGt(perp.makerDetails(makerId).liquidity, 0);
    }

    function test_markets_ShareImplementationButUpgradeIndependently() public {
        Perp second = Perp(
            PERP_FACTORY.createPerp(
                MAKER_1_HOLDER,
                address(marketGovernor),
                modules,
                5 minutes,
                LATENCY,
                bytes32("second"),
                openWithdrawalConfig()
            )
        );
        assertEq(_implementation(address(second)), address(implementation));

        vm.prank(PERP_OWNER);
        perp.upgradeToAndCall(address(nextImplementation), "");

        assertEq(_implementation(address(perp)), address(nextImplementation));
        assertEq(_implementation(address(second)), address(implementation));
        assertEq(second.owner(), MAKER_1_HOLDER);
        assertEq(second.emaWindow(), 5 minutes);
        assertEq(perp.emaWindow(), EMA_WINDOW);
        assertNotEq(PoolId.unwrap(perp.poolId()), PoolId.unwrap(second.poolId()));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    function _initialize(Perp target) internal {
        target.initialize(
            PROTOCOL_FEE_MANAGER,
            PROTOCOL_FEE,
            PERP_OWNER,
            address(marketGovernor),
            marketController,
            modules,
            marketPoolKey,
            EMA_WINDOW,
            LATENCY,
            uint128(INITIAL_INDEX)
        );
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    /// @dev Hash of every stored field the upgrade must leave untouched.
    function _marketState(uint256 makerId, uint256 takerId) internal view returns (bytes32) {
        return keccak256(
            bytes.concat(
                abi.encode(
                    perp.positions(makerId),
                    perp.makerDetails(makerId),
                    perp.positions(takerId),
                    perp.takerDetails(takerId),
                    perp.positionOwner(makerId),
                    perp.positionOwner(takerId)
                ),
                abi.encode(
                    perp.feeFund(),
                    perp.solvencyState(),
                    perp.openInterest(),
                    perp.capacity(),
                    perp.rates(),
                    perp.cumulatives(),
                    perp.fundingState(),
                    perp.utilizationBand()
                ),
                abi.encode(
                    perp.owner(),
                    perp.governor(),
                    perp.modules(),
                    perp.nextPosId(),
                    perp.protocolFee(),
                    perp.tvlCap(),
                    perp.emaWindow(),
                    perp.latency(),
                    perp.withdrawalController(),
                    perp.permissionlessDonationsEnabled()
                ),
                abi.encode(perp.protocolFeeManager(), perp.poolId(), perp.currency0(), perp.currency1(), perp.hooks())
            )
        );
    }
}
