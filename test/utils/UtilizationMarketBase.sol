// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {Funding} from "src/modules/Funding.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {Modules} from "src/libraries/Structs.sol";
import {USDC, WAD} from "src/libraries/Constants.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";

abstract contract UtilizationMarketBase is Base {
    using SafeTransferLib for address;

    function configureUtilization(IFees feeModule, IPriceImpact bandModule) internal {
        Modules memory m = modules;
        m.priceImpact = bandModule;
        m.funding = new Funding(address(this), 0, WAD);
        m.pricing = new Pricing(address(this), 0);
        m.fees = feeModule;
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        perp = createPerp(m);
        deal(USDC, address(this), 10_000_000e6);
        USDC.safeApprove(address(perp), type(uint256).max);
    }
}
