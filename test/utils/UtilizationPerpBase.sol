// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IFees } from "src/interfaces/modules/IFees.sol";
import { WAD } from "src/libraries/Constants.sol";
import { Modules } from "src/libraries/Structs.sol";
import { Funding } from "src/modules/Funding.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Pricing } from "src/modules/Pricing.sol";

import { Base } from "../Base.sol";

/// @dev Market of the utilization suites: no funding, no mark premium and no protocol fee, so only utilization fees
/// move margin, and `band` bounds the liquidity that counts as capacity.
abstract contract UtilizationPerpBase is Base {
    PriceImpact internal band;

    /// @dev Replaces `perp` with a utilization market that charges `feeModule`, with a `WIDE_BAND` band. Zeroes the
    /// protocol fee.
    function createUtilizationPerp(IFees feeModule) internal {
        band = new PriceImpact(users.owner, WIDE_BAND);
        Modules memory m = modules;
        m.priceImpact = band;
        m.funding = new Funding(users.owner, 0, WAD);
        m.pricing = new Pricing(users.owner, 0);
        m.fees = feeModule;
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        perp = createPerp(m);
    }
}
