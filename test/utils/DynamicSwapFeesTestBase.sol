// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IFees } from "src/interfaces/modules/IFees.sol";
import { E6, TICK_SPACING } from "src/libraries/Constants.sol";
import { Modules } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";
import { Base } from "./../Base.sol";
import { IPerpMock } from "./../mocks/IPerpMock.sol";

/// @dev Shared market setup and position helpers for liquidity-dependent swap fees.
abstract contract DynamicSwapFeesTestBase is Base {
    /// @dev Active liquidity of the honest maker; the liquidity-dependent fee mocks switch regime above it.
    uint128 internal constant HONEST_LIQUIDITY = 335e6;

    // the narrow JIT or dust range spans the tick spacing just below BOUNDARY
    int24 internal constant BOUNDARY = 39_150;
    int24 internal constant NARROW_TICK_LOWER = BOUNDARY - TICK_SPACING;

    uint128 internal constant JIT_LIQUIDITY = 5 * HONEST_LIQUIDITY;
    uint128 internal constant MAKER_MARGIN = 1000e6;
    int256 internal constant TAKER_SIZE = 0.2e6;

    Fees internal dynamicFees;

    function setUp() public override {
        super.setUp();

        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        dynamicFees = new Fees(
            users.owner,
            0,
            0,
            Fees.LpFeeConfig(PRODUCTION_LP_FEE, TARGET_LP_FEE, HONEST_LIQUIDITY, 0, E6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );
        vm.label(address(dynamicFees), "dynamicFees");
        updateBeacon(indexInsideTick(BOUNDARY - 1));
        perp = _createPerp(dynamicFees);
    }

    /// @dev A perp with the default modules except `_fees`, at the current index and protocol fee.
    function _createPerp(IFees _fees) internal returns (IPerpMock) {
        Modules memory m = modules;
        m.fees = _fees;
        return createPerp(m);
    }

    function _openMaker(address holder, int24 lower, int24 upper, uint128 liquidity) internal {
        openMaker(makerParams(holder, MAKER_MARGIN, lower, upper, liquidity));
    }

    /// @dev Opens a taker with no fee cap, so the fee charged is what the test measures.
    function _openTaker(address holder, uint128 margin, int256 perpDelta) internal returns (uint256) {
        return openTaker(takerParams(holder, margin, perpDelta, type(uint256).max));
    }
}
