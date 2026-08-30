// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {WidePriceImpact} from "../../utils/PerpTestModules.sol";

/// @dev The close-liquidity invariant made physical: with the price-impact band disabled, whatever OI the
/// coverage checks admitted through a random sequence of maker adds, taker opens, and partial maker removals
/// can always be unwound in full without the pool ever failing to fill.
contract PhysicalCapacityFuzzTest is BaseFuzz {
    uint128 internal constant FUZZ_MAKER_MARGIN = 1_000e6;
    uint128 internal constant FUZZ_TAKER_MARGIN = 50e6;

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

    /// @dev Fuzz counterexample: three shorts sell into two ranges below the genesis price until
    /// oi.short == shortClose exactly; V4's pool-favouring sqrt-price rounding leaves the real above-price
    /// depth fractionally under the ledger, and the floor at the range boundary fills the last close one
    /// atom short.
    function test_allAdmittedOiCloses_ShortSideBoundaryDust() public {
        _openChurnAndCloseAll(11273214533723770356078137369607053292473454);
    }

    function _openChurnAndCloseAll(uint256 seed) internal {
        (, Perp perp,) =
            deployBeaconAndPerp(openWithdrawalConfig(), pricing, funding, fees, marginRatios, new WidePriceImpact());

        uint256 makerCount = 2 + seed % 2;
        uint256[] memory makerIds = new uint256[](makerCount);
        address[] memory makerHolders = new address[](makerCount);
        for (uint256 i = 0; i < makerCount; i++) {
            (int24 tickLower, int24 tickUpper) = _pickRange(_sub(seed, "range", i));
            uint128 liquidity = uint128(_bound(_sub(seed, "liquidity", i), 1e7, 3e8));
            makerHolders[i] = makeAddr(string.concat("fuzzMaker", vm.toString(i)));
            makerIds[i] =
                openMaker(perp, makerHolders[i], makerHolders[i], FUZZ_MAKER_MARGIN, liquidity, tickLower, tickUpper);
        }

        // takers: mixed directions and sizes; coverage or health rejections are fine, admitted OI is what counts
        uint256[] memory takerIds = new uint256[](4);
        address[] memory takerHolders = new address[](4);
        uint256 takerCount;
        for (uint256 j = 0; j < 4; j++) {
            int256 perpDelta = _bound(int256(_sub(seed, "taker", j) % (1.6e6 + 1)) - 0.8e6, -0.8e6, 0.8e6);
            if (perpDelta == 0) perpDelta = 1;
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

        // every admitted position unwinds in full: a fill failure here is the bug the ledger exists to prevent
        for (uint256 k = 0; k < takerCount; k++) {
            int256 closeDelta = -perp.positions(takerIds[k]).delta.amount0();
            vm.prank(takerHolders[k]);
            try perp.adjustTaker(
                AdjustTakerParams({
                    posId: takerIds[k],
                    marginDelta: 0,
                    perpDelta: closeDelta,
                    amt1Limit: closeDelta > 0 ? MAX_AMT1_IN : 0,
                    reduceOnly: true,
                    deadline: EXPIRE_AFTER
                })
            ) {}
            catch (bytes memory reason) {
                assertNotEq(bytes4(reason), InsufficientLiquidityToFill.selector, "close could not be filled");
                // an underwater taker cannot close voluntarily; its forced full close swaps the same amount
                assertEq(bytes4(reason), NegativeEquity.selector, "unexpected close revert");
                vm.prank(makeAddr("fuzzLiquidator"));
                perp.liquidateTaker(
                    takerIds[k], makeAddr("fuzzLiquidator"), uint128(uint256(closeDelta < 0 ? -closeDelta : closeDelta))
                );
            }
            assertEq(perp.positionOwner(takerIds[k]), address(0), "position still open");
        }

        OpenInterest memory oi = perp.openInterest();
        assertEq(oi.long, 0);
        assertEq(oi.short, 0);
    }
}
