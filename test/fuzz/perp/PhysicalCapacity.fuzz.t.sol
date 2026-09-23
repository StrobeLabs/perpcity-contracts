// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, TICK_SPACING} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

/// @dev The close-liquidity invariant made physical: with the price-impact band disabled, whatever OI the
/// coverage checks admitted through random maker adds, taker opens, and partial maker removals can always be
/// unwound in full, at worst after a dust-sized liquidity repair. V4 rounds swap segments in the pool's
/// favour, so executable short-close (buy) depth can sit a few atoms below the ledger and a full close at
/// exact `oi.short == shortClose` can be filled short; the sell side is only ever under-reported, so a
/// long-close fill failure is a hard bug. A repair maker capped at MAX_CLOSE_DUST atoms of above-price
/// inventory must restore the fill, so a successful retry bounds the shortfall by that dust.
contract PhysicalCapacityFuzzTest is BaseFuzz {
    uint128 internal constant FUZZ_MAKER_MARGIN = 1_000e6;
    uint128 internal constant FUZZ_TAKER_MARGIN = 50e6;
    /// @dev Bound on the executable short-close shortfall, in perp atoms: one swap's worth of the invariant
    /// suite's ledger-reconciliation tolerance (PHYS_RECON_PER_SWAP_TOLERANCE in PerpInvariant.t.sol).
    uint256 internal constant MAX_CLOSE_DUST = 16;

    /// @dev Straddling, one-sided, shared-tick, and wide ranges around the genesis price (~tick 39120).
    function _pickRange(uint256 rangeSeed) internal pure returns (int24 tickLower, int24 tickUpper) {
        uint256 choice = rangeSeed % 5;
        if (choice == 0) return (36870, 40950);
        if (choice == 1) return (38700, 39540);
        if (choice == 2) return (33000, 36870);
        if (choice == 3) return (40950, 44700);
        return (33000, 44700);
    }

    function _sub(uint256 seed, string memory tag, uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, tag, i)));
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: ci.fuzz.runs = 3000
    function testFuzz_allAdmittedOiClosesWithPriceImpactDisabled(uint256 seed) public {
        _openChurnAndCloseAll(seed);
    }

    /// @dev Regression pin of the rounding residual: three shorts sell into two ranges below the genesis
    /// price until oi.short == shortClose exactly; V4's pool-favouring sqrt-price rounding leaves the real
    /// above-price depth fractionally under the ledger, and the last full close fills one atom short. The
    /// dust repair must be both necessary (the seed still reproduces the shortfall) and sufficient.
    function test_allAdmittedOiCloses_ShortSideBoundaryDust() public {
        uint256 repairs = _openChurnAndCloseAll(11273214533723770356078137369607053292473454);
        assertGt(repairs, 0, "seed no longer reproduces the short-close boundary shortfall");
    }

    function _openChurnAndCloseAll(uint256 seed) internal returns (uint256 repairs) {
        (, Perp perp,) =
            deployBeaconAndPerp(openWithdrawalConfig(), pricing, funding, fees, marginRatios, new WidePriceImpact());

        // makers: health rejections (e.g. wide high-liquidity ranges exceeding the margin) are fine,
        // whatever opened is what backs the market
        uint256 makerCount = 2 + seed % 2;
        uint256[] memory makerIds = new uint256[](makerCount);
        address[] memory makerHolders = new address[](makerCount);
        for (uint256 i = 0; i < makerCount; i++) {
            (int24 tickLower, int24 tickUpper) = _pickRange(_sub(seed, "range", i));
            uint128 liquidity = uint128(_bound(_sub(seed, "liquidity", i), 1e7, 3e8));
            makerHolders[i] = makeAddr(string.concat("fuzzMaker", vm.toString(i)));
            deal(USDC, makerHolders[i], FUZZ_MAKER_MARGIN);
            vm.startPrank(makerHolders[i]);
            SafeTransferLib.safeApprove(USDC, address(perp), FUZZ_MAKER_MARGIN);
            try perp.openMaker(
                OpenMakerParams({
                    holder: makerHolders[i],
                    margin: FUZZ_MAKER_MARGIN,
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidity: liquidity,
                    maxAmt0In: MAX_AMT0_IN,
                    maxAmt1In: MAX_AMT1_IN,
                    deadline: EXPIRE_AFTER
                })
            ) returns (
                uint256 posId
            ) {
                makerIds[i] = posId;
            } catch {}
            vm.stopPrank();
        }

        // takers: mixed directions and sizes; coverage or health rejections are fine, admitted OI is what counts
        uint256[] memory takerIds = new uint256[](4);
        address[] memory takerHolders = new address[](4);
        uint256 takerCount;
        for (uint256 j = 0; j < 4; j++) {
            int256 perpDelta = _boundPerpDelta(int256(_sub(seed, "taker", j) % (1.6e6 + 1)) - 0.8e6, 0.8e6);
            address holder = makeAddr(string.concat("fuzzTaker", vm.toString(j)));
            deal(USDC, holder, FUZZ_TAKER_MARGIN);
            vm.startPrank(holder);
            SafeTransferLib.safeApprove(USDC, address(perp), FUZZ_TAKER_MARGIN);
            try perp.openTaker(
                OpenTakerParams({
                    holder: holder,
                    margin: FUZZ_TAKER_MARGIN,
                    perpDelta: perpDelta,
                    amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 1,
                    maxTotalFee: boundUSwapFee(perpDelta),
                    deadline: EXPIRE_AFTER
                })
            ) returns (
                uint256 posId
            ) {
                takerIds[takerCount] = posId;
                takerHolders[takerCount] = holder;
                takerCount++;
            } catch {}
            vm.stopPrank();
        }

        // maker churn the coverage check admits: partial removals of 10%..90%
        for (uint256 i = 0; i < makerCount; i++) {
            uint128 liquidity = perp.makerDetails(makerIds[i]).liquidity;
            uint128 removed = uint128(uint256(liquidity) * (1 + _sub(seed, "remove", i) % 9) / 10);
            if (removed == 0) continue;
            vm.prank(makerHolders[i]);
            try perp.adjustMaker(
                AdjustMakerParams({
                    posId: makerIds[i],
                    marginDelta: 0,
                    liquidityDelta: -int128(removed),
                    amt0Limit: 0,
                    amt1Limit: 0,
                    deadline: EXPIRE_AFTER
                })
            ) {}
                catch {}
        }

        // every admitted position unwinds in full: a sell-side fill failure is the bug the ledger exists to
        // prevent, and a buy-side one must be within the dust a MAX_CLOSE_DUST-capped repair maker restores
        for (uint256 k = 0; k < takerCount; k++) {
            int256 closeDelta = -perp.positions(takerIds[k]).delta.amount0();
            bytes4 reason = _closeFull(perp, takerIds[k], takerHolders[k], closeDelta);

            if (reason == Errors.InsufficientLiquidityToFill.selector) {
                assertGt(closeDelta, 0, "long close could not be filled");
                _repairShortCloseDust(perp);
                repairs++;
                reason = _closeFull(perp, takerIds[k], takerHolders[k], closeDelta);
                assertNotEq(
                    bytes32(reason), bytes32(Errors.InsufficientLiquidityToFill.selector), "shortfall exceeds dust"
                );
            }

            if (reason == Errors.NegativeEquity.selector) {
                // an underwater taker cannot close voluntarily; its forced full close swaps the same amount
                reason = _liquidateFull(perp, takerIds[k], closeDelta);
                if (reason == Errors.InsufficientLiquidityToFill.selector) {
                    assertGt(closeDelta, 0, "long liquidation could not be filled");
                    _repairShortCloseDust(perp);
                    repairs++;
                    reason = _liquidateFull(perp, takerIds[k], closeDelta);
                }
                assertEq(bytes32(reason), bytes32(0), "unexpected liquidation revert");
            } else {
                assertEq(bytes32(reason), bytes32(0), "unexpected close revert");
            }
            assertEq(perp.positionOwner(takerIds[k]), address(0), "position still open");
        }

        OpenInterest memory oi = perp.openInterest();
        assertEq(oi.long, 0);
        assertEq(oi.short, 0);
    }

    /// @dev Full voluntary close; returns bytes4(0) on success and the revert selector otherwise.
    function _closeFull(Perp perp, uint256 posId, address holder, int256 closeDelta) internal returns (bytes4) {
        vm.prank(holder);
        try perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: closeDelta,
                amt1Limit: closeDelta > 0 ? MAX_AMT1_IN : 0,
                maxTotalFee: boundUSwapFee(closeDelta),
                reduceOnly: true,
                deadline: EXPIRE_AFTER
            })
        ) {
            return bytes4(0);
        } catch (bytes memory reason) {
            return bytes4(reason);
        }
    }

    /// @dev Full forced close; returns bytes4(0) on success and the revert selector otherwise.
    function _liquidateFull(Perp perp, uint256 posId, int256 closeDelta) internal returns (bytes4) {
        vm.prank(makeAddr("fuzzLiquidator"));
        try perp.liquidateTaker(
            posId, makeAddr("fuzzLiquidator"), uint128(uint256(closeDelta < 0 ? -closeDelta : closeDelta))
        ) {
            return bytes4(0);
        } catch (bytes memory reason) {
            return bytes4(reason);
        }
    }

    /// @dev Permissionless recovery for the short-close rounding residual: a sliver of fresh liquidity just
    /// above the AMM price. Sized from MAX_CLOSE_DUST atoms of amount0 with both roundings flooring, it
    /// restores at most that much buy depth, so a successful retry proves the shortfall was within the bound.
    function _repairShortCloseDust(Perp perp) internal {
        (int24 tick,,,) = perp.poolState();
        int24 tickLower = (tick / TICK_SPACING + 2) * TICK_SPACING;
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount0(
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickLower + TICK_SPACING),
            MAX_CLOSE_DUST
        );
        address holder = makeAddr("dustRepairMaker");
        openMaker(perp, holder, holder, FUZZ_MAKER_MARGIN, liquidity, tickLower, tickLower + TICK_SPACING);
    }
}
