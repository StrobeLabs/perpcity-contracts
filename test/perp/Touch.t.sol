// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "../../src/Perp.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract TouchTest is Base {
    using FixedPointMathLib for uint256;

    function test_touch_success_updates_cumulatives_then_rates() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);
        openTaker(perp, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

        vm.warp(block.timestamp + 1 days);

        (IPerp.Snapshot memory snap, IPerp.Cumulatives memory previewedCumulatives) = perp.previewAccrual();

        vm.prank(makeAddr("caller"));
        perp.touch();

        (
            uint256 badDebtX96,
            int256 fundingX96,
            int256 fundingDivSqrtPX96,
            uint256 longUtilFeePaymentsX96,
            uint256 shortUtilFeePaymentsX96,
            uint256 longUtilFeeEarningsX96,
            uint256 shortUtilFeeEarningsX96
        ) = perp.cumulatives();
        assertEq(badDebtX96, previewedCumulatives.badDebtX96);
        assertEq(fundingX96, previewedCumulatives.fundingX96);
        assertEq(fundingDivSqrtPX96, previewedCumulatives.fundingDivSqrtPX96);
        assertEq(longUtilFeePaymentsX96, previewedCumulatives.longUtilFeePaymentsX96);
        assertEq(shortUtilFeePaymentsX96, previewedCumulatives.shortUtilFeePaymentsX96);
        assertEq(longUtilFeeEarningsX96, previewedCumulatives.longUtilFeeEarningsX96);
        assertEq(shortUtilFeeEarningsX96, previewedCumulatives.shortUtilFeeEarningsX96);

        IPerp.Rates memory _rates = rates(perp);
        assertEq(_rates.lastTouch, block.timestamp);
        (uint128 longOi, uint128 shortOi) = perp.openInterest();
        (uint128 longCapacity, uint128 shortCapacity) = perp.capacity();
        uint24 longUtilization = uint24(uint256(longOi).fullMulDiv(1e6, longCapacity));
        uint24 shortUtilization = shortOi == 0 ? 0 : uint24(uint256(shortOi).fullMulDiv(1e6, shortCapacity));
        (uint96 expectedLongUtilFeePerDay, uint96 expectedShortUtilFeePerDay) =
            perp.FEES().utilFees(longUtilization, shortUtilization);
        assertEq(_rates.longUtilFeePerDay, expectedLongUtilFeePerDay);
        assertEq(_rates.shortUtilFeePerDay, expectedShortUtilFeePerDay);

        (uint128 expectedEmaAmmPriceX96, uint128 expectedEmaIndexX96) =
            perp.emas(snap.emaAmmPriceX96, snap.emaIndexX96, snap.ammPriceX96, snap.indexX96, 0);
        assertEq(_rates.emaAmmPriceX96, expectedEmaAmmPriceX96);
        assertEq(_rates.emaIndexX96, expectedEmaIndexX96);

        int96 expectedFundingPerDay =
            perp.FUNDING().funding(snap.ammPriceX96, snap.indexX96, expectedEmaAmmPriceX96, expectedEmaIndexX96);
        assertEq(_rates.fundingPerDay, expectedFundingPerDay);
    }
}
