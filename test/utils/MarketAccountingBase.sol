// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../UnitBase.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../src/libraries/Constants.sol";
import "../../src/libraries/Structs.sol";

/// @dev A market with one maker and one taker, shared by cash-accounting regressions.
abstract contract MarketAccountingBase is Base {
    using SafeTransferLib for address;

    Perp internal perp;
    uint256 internal makerId;
    uint256 internal takerId;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setTimelock, (1 days)));
        perp.setTimelock(1 days);
        vm.stopPrank();
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerId = perp.openMaker(maker1Params);
        vm.stopPrank();
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function _accounted() internal view returns (uint256) {
        FeeFund memory fees = perp.feeFund();
        return uint256(perp.solvencyState().totalMargin) + uint256(fees.insurance) + uint256(fees.creatorFees)
            + uint256(fees.protocolFees);
    }
}
