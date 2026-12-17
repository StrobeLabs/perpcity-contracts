// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Perp} from "../../src/Perp.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {USDC, LEGION_MASTER_WALLET} from "../../src/libraries/Constants.sol";
import {UsdcRecovered} from "../../src/libraries/Events.sol";

/// @dev Upgrades the v0.2.2-upgradeable Arbitrum markets to the recovery implementation as their Safe owner would,
/// with recoverUsdc as the atomic migration call. Needs ARBITRUM_RPC_URL serving state at FORK_BLOCK; skipped if unset.
contract RecoverUsdcForkTest is Test {
    using SafeTransferLib for address;

    /// @dev The block that deployed RECOVERY_IMPLEMENTATION.
    uint256 internal constant FORK_BLOCK = 534_214_167;
    address internal constant SAFE = 0x2D0be18386297d833E63d0B1F6bc93F391aF6F93;
    address internal constant LIVE_IMPLEMENTATION = 0x9b74b1ff217bdE6EB0e221Ca11034D67187EF9d3;
    address internal constant RECOVERY_IMPLEMENTATION = 0x1C3C6F425f020282A5310AC38d432BD7092c65cc;
    /// @dev The USDC held by all markets at FORK_BLOCK.
    uint256 internal constant TOTAL_USDC = 13_786_470_968;

    address[10] internal markets = [
        0x1C4424B8d6A8c27e7a2D3e81D5ff9Da6396F67DE, // ELYREV
        0xb9F540CE4315e7F4382C96532f8eC3903899D86d, // HORMUZ-SHIPS
        0x8614c6AF5c3Db50E694D37c4147A3C3891b0E877, // IMI
        0x362D46B99667C82C56AeF041E237856d811AfE3F, // MEME50
        0x96d1f719287946397A99170594e1e7Ff75070490, // NYCDART
        0x5B3d5ceadb363F63C9FC343aB6D61D01cAAE0c37, // NYCRT
        0xFD40006F4DbB8B89Bc38C774615995e786302e64, // PAPERTRADE
        0x9D9881EE7D8eAA577B77ca2cEa657627533998C9, // PKMN-RWA
        0xA920625DB2345086b16A5E13a4E64270258077b2, // PUMPREV
        0xb94d7F15469c94ce54c0C7464F5A95f2c21cB4d0 // USFA
    ];

    event Upgraded(address indexed implementation);

    function setUp() public {
        if (bytes(vm.envOr("ARBITRUM_RPC_URL", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum", FORK_BLOCK);
    }

    function test_UpgradeAndRecoverAllMarkets() public {
        uint256 walletBefore = USDC.balanceOf(LEGION_MASTER_WALLET);
        uint256 recovered;
        for (uint256 i; i < markets.length; ++i) {
            Perp market = Perp(markets[i]);
            assertEq(_implementation(market), LIVE_IMPLEMENTATION);
            assertEq(market.owner(), SAFE);
            uint256 balance = USDC.balanceOf(address(market));
            assertGt(balance, 0);
            bytes32 stateBefore = _state(market);

            vm.expectEmit(true, false, false, false, address(market));
            emit Upgraded(RECOVERY_IMPLEMENTATION);
            vm.expectEmit(false, false, false, true, address(market));
            emit UsdcRecovered(balance);
            vm.prank(SAFE);
            market.upgradeToAndCall(RECOVERY_IMPLEMENTATION, abi.encodeCall(Perp.recoverUsdc, ()));

            assertEq(_implementation(market), RECOVERY_IMPLEMENTATION);
            assertEq(USDC.balanceOf(address(market)), 0);
            assertEq(_state(market), stateBefore, "upgrade and recovery leave market storage unchanged");
            recovered += balance;
        }
        assertEq(recovered, TOTAL_USDC);
        assertEq(USDC.balanceOf(LEGION_MASTER_WALLET), walletBefore + TOTAL_USDC);
    }

    function test_OnlySafeCanUpgradeOrRecover() public {
        Perp market = Perp(markets[0]);
        vm.expectRevert(Ownable.Unauthorized.selector);
        market.upgradeToAndCall(RECOVERY_IMPLEMENTATION, abi.encodeCall(Perp.recoverUsdc, ()));

        vm.prank(SAFE);
        market.upgradeToAndCall(RECOVERY_IMPLEMENTATION, "");
        vm.expectRevert(Ownable.Unauthorized.selector);
        market.recoverUsdc();

        vm.prank(SAFE);
        assertEq(market.recoverUsdc(), 182_633_451);
    }

    function test_RecoveryImplementationKeepsUpgradesOpen() public {
        Perp market = Perp(markets[0]);
        vm.startPrank(SAFE);
        market.upgradeToAndCall(RECOVERY_IMPLEMENTATION, abi.encodeCall(Perp.recoverUsdc, ()));
        market.upgradeToAndCall(LIVE_IMPLEMENTATION, "");
        vm.stopPrank();
        assertEq(_implementation(market), LIVE_IMPLEMENTATION);
    }

    function test_RecoveryImplementationIsLocked() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        Perp(RECOVERY_IMPLEMENTATION).recoverUsdc();
        assertEq(Perp(RECOVERY_IMPLEMENTATION).owner(), address(0));
    }

    function _implementation(Perp market) internal view returns (address) {
        return address(uint160(uint256(vm.load(address(market), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    /// @dev Hashes the market's configuration and accounting, excluding its USDC balance.
    function _state(Perp market) internal view returns (bytes32) {
        uint256 lastPosId = market.nextPosId() - 1;
        (, bytes memory modules) = address(market).staticcall(abi.encodeWithSelector(market.modules.selector));
        return keccak256(
            abi.encode(
                abi.encode(market.owner(), market.name(), market.symbol(), market.tokenURI(0), modules),
                abi.encode(market.POOL_ID(), market.poolKey(), market.EMA_WINDOW(), market.protocolFee()),
                abi.encode(market.nextPosId(), market.timelock(), market.solvencyState(), market.feeFund()),
                abi.encode(market.openInterest(), market.capacity(), market.rates(), market.cumulatives()),
                abi.encode(market.positions(lastPosId), market.makerDetails(lastPosId), market.takerDetails(lastPosId))
            )
        );
    }
}
