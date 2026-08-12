// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, Q96, WAD} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IProofUpdatable} from "@strobe/beacons/src/interfaces/IProofUpdatable.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";

/// @title Repro_AmmLiquidity — Mechanism I (unbacked AMM slot0 ingested into oracle state)
/// @notice PoCs for the min-active-liquidity gate + beacon re-anchor. V4 slot0 is written once at
///         createPerp and persists through a zero-liquidity epoch; the beacon index keeps moving.
///         Baseline blends the *stale/unbacked* slot0 into emaAmm, opening a persistent AMM/index
///         funding spread (rd2-M-12 forced liquidation, rd3-M-04 funding extraction). The fix
///         re-anchors the AMM observation to the beacon index while active liquidity is below
///         MIN_ACTIVE_LIQUIDITY, so oracle state tracks the live index instead of the dead spot.
///
/// Uses IdentityBeacon (no freshness metadata) so mechanism G's staleness gate stays dormant and
/// these tests isolate the mechanism-I liquidity gate.
contract Repro_AmmLiquidity is Base {
    Perp internal perp;
    IBeacon internal beacon;
    uint256 internal ownerPk;
    uint256 internal beaconNonce = 1;

    function setUp() public override {
        super.setUp();
        (beacon, perp,) = deployBeaconAndPerp();
        (, ownerPk) = makeAddrAndKey("owner");
    }

    /// @dev Publish a signed IdentityBeacon report setting index() == idx (2^96-scaled).
    function _updateBeacon(uint256 idx) internal {
        uint256[] memory measurement = new uint256[](1);
        measurement[0] = idx;
        uint256 nonce = beaconNonce++;
        bytes memory inputs = abi.encode(measurement, nonce);
        ECDSAVerifier v = ECDSAVerifier(address(IProofUpdatable(address(beacon)).verifier()));
        bytes32 digest = v.digest(measurement, nonce);
        (uint8 sv, bytes32 r, bytes32 s) = vm.sign(ownerPk, digest);
        IProofUpdatable(address(beacon)).update(abi.encodePacked(r, s, sv), inputs);
    }

    function _fundingPerDay() internal view returns (int256) {
        return int256(perp.rates().fundingPerDay);
    }

    /* ============================================================ rd2-M-12
     * Zero-liquidity gap poisons the AMM EMA. With no in-range liquidity the pool spot is
     * economically unbacked; accrual that blends it into emaAmm opens an AMM/index spread that the
     * funding rate then charges — the lever that force-liquidates a victim taker. The fix re-anchors
     * the AMM observation to the live index, so the spread (and the wrongful funding) never forms. */
    function test_rd2_M_12_zero_liquidity_gap_poisons_amm_ema() public {
        // No maker has been added -> active liquidity is zero; slot0 is frozen at the 50 bootstrap.
        (,,, uint128 liq) = perp.poolState();
        assertEq(liq, 0, "market is dormant (zero active liquidity)");

        // The live index moves far from the frozen slot0 (50 -> 100).
        _updateBeacon(100 * Q96);

        // Idle past the EMA window and settle. Baseline blends the stale slot0 (50) into emaAmm while
        // emaIndex converges to 100, so funding = (emaAmm - emaIndex) is a large, unbacked spread.
        // The fix re-anchored the AMM observation to the index, so both EMAs sit at 100 and funding ~= 0.
        skip(30 days);
        perp.touch();

        int256 fpd = _fundingPerDay();
        // Fixed outcome: the unbacked spread is gone. (At baseline this is ~ -50e18.)
        assertLt(fpd, int256(1e18), "funding not driven positive by re-anchor");
        assertGt(fpd, -int256(1e18), "AMM EMA re-anchored to index -> no unbacked funding spread");
    }

    /* ============================================================ rd3-M-04
     * Dormant market forces makers to reopen at the stale AMM price. slot0 is stuck at the bootstrap
     * 50 through the dormancy; the index has moved to 100. The FIRST liquidity add after the
     * zero-liquidity epoch runs accrue() BEFORE modifyLiq() (still zero liquidity at that instant),
     * so the fix reseeds the AMM EMA from the live index at reopen. Baseline reopens anchored to the
     * dead 50 spot, leaving the AMM/index funding spread a searcher extracts. */
    function test_rd3_M_04_dormant_reopen_reanchors_amm_ema() public {
        (,,, uint128 liq) = perp.poolState();
        assertEq(liq, 0, "market is dormant at bootstrap");

        // Large publicly observable index move during dormancy.
        _updateBeacon(100 * Q96);
        skip(30 days);

        // A maker reopens the market. accrue() fires first (liquidity still 0) and re-anchors the AMM
        // observation to the index, so the reopened market's oracle state is index-aligned.
        address m = makeAddr("reopenMaker");
        uint128 margin = 100_000e6;
        deal(USDC, m, margin);
        vm.startPrank(m);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        perp.openMaker(
            OpenMakerParams({
                holder: m,
                margin: margin,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: 1e9,
                maxAmt0In: type(uint256).max,
                maxAmt1In: type(uint256).max
            })
        );
        vm.stopPrank();

        // Fixed: reopen reseeded emaAmm to the live index -> the AMM/index funding spread that a
        // searcher would extract is collapsed. (At baseline funding stays ~ -50e18 on the stale spread.)
        int256 fpd = _fundingPerDay();
        assertLt(fpd, int256(1e18), "reopen did not leave a positive spread");
        assertGt(fpd, -int256(1e18), "reopen re-anchored AMM EMA to index -> no extractable spread");
    }
}
