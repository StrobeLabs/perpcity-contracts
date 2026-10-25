// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {Perp} from "src/Perp.sol";
import {USDC} from "src/libraries/Constants.sol";
import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {Store} from "../../invariant/Store/Store.sol";

contract TvlCapReplayHarness is EchidnaTester {
    function market() external view returns (Perp) {
        return perp;
    }

    function book() external view returns (Store) {
        return store;
    }
}

contract TvlCapHandlerTest is Test {
    TvlCapReplayHarness internal tester;
    Perp internal perp;
    Store internal store;

    function setUp() public {
        tester = new TvlCapReplayHarness();
        perp = tester.market();
        store = tester.book();
        tester.openMaker(0, 3000e6, 1e8, 0, 0, 1);
        assertEq(store.activePositions().length, 1, "fixture opens a maker");
    }

    function test_capHandlers_AllowAboveCapState_RejectIngress_AllowExits() public {
        uint256 tvlBefore = perp.accountedTvl();
        uint256 custodyBefore = SafeTransferLib.balanceOf(USDC, address(perp));
        tester.lowerTvlCap(1e6);
        assertEq(perp.tvlCap(), 1e6, "owner can lower below existing TVL");
        assertGt(tvlBefore, perp.tvlCap());
        assertEq(perp.accountedTvl(), tvlBefore);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), custodyBefore);
        assertTrue(tester.echidna_positiveIngressRespectsTvlCap(), "existing TVL remains valid");

        uint256 ingressBefore = store.totalUsdcIn();
        tester.donate(1);
        assertTrue(tester.echidna_positiveIngressRespectsTvlCap(), "over-cap donation must not succeed");
        assertEq(store.totalUsdcIn(), ingressBefore, "failed ingress is not recorded");
        assertEq(perp.accountedTvl(), tvlBefore);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), custodyBefore);

        tester.setTvlCap(2e6);
        assertEq(perp.tvlCap(), 2e6, "governor may also set below existing TVL");
        uint256 posId = store.activePositions()[0];
        address holder = perp.positionOwner(posId);
        uint256 walletBefore = SafeTransferLib.balanceOf(USDC, holder);
        for (uint256 i = 1; i <= 2; i++) {
            tester.moveMaker(0, 0, 0, 1e8, -int128(1e6), 0);
            assertEq(SafeTransferLib.balanceOf(USDC, holder), walletBefore + i * 1e6, "exit remains available");
            assertEq(perp.accountedTvl(), tvlBefore - i * 1e6);
            assertEq(store.totalUsdcOut(), i * 1e6, "each exit is recorded once");
        }
        assertGt(perp.accountedTvl(), perp.tvlCap(), "exit need not restore the cap");
        assertTrue(tester.echidna_positiveIngressRespectsTvlCap(), "exit cannot violate ingress cap");
        assertTrue(tester.echidna_solvency(), "accounting remains custody-backed");
        assertTrue(tester.echidna_usdcConserved(), "custody and recorded flows reconcile");
        assertTrue(tester.echidna_accountingFlowsMatch(), "failed ingress and exit preserve flow accounting");
        assertTrue(tester.echidna_noUnexpectedRevert(), "cap failures use the expected error");
    }
}
