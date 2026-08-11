// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {Funding} from "../../mocks/Funding.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {PricePair} from "../../../src/libraries/Structs.sol";
import {MAX_FUNDING_PER_DAY, Q96} from "../../../src/libraries/Constants.sol";

/// @dev A funding module that ignores its inputs and always returns a fixed, out-of-spec rate. Used
/// to prove that PerpLogic clamps whatever a (possibly misconfigured) module returns to the
/// IFunding-documented cap at the consumption boundary.
contract OutOfSpecFunding is IFunding {
    int88 internal immutable rate;

    constructor(int88 rate_) {
        rate = rate_;
    }

    function funding(PricePair memory, PricePair memory) external view returns (int88) {
        return rate;
    }
}

/// @title FundingClampTest
/// @notice Mechanism Z — funding magnitude clamp. The IFunding interface documents that the absolute
/// funding rate must be <= 1e18 (100%) per day, but nothing enforced it. These tests assert that:
///   (1) the reference funding module honors its own documented contract (returns exactly +/-1e18 on
///       divergent EMAs), and
///   (2) PerpLogic clamps whatever the funding module returns to +/-MAX_FUNDING_PER_DAY at the
///       consumption boundary, so a misconfigured/out-of-spec module can never inject a
///       solvency-breaking rate into `Rates.fundingPerDay`.
contract FundingClampTest is Base {
    Perp public perp;
    Funding public referenceFunding;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );
        referenceFunding = new Funding();
    }

    /* ------------------------------------------------ reference module honors the documented cap */

    function test_referenceModule_clampsPositiveDivergence() public view {
        // A divergence of more than one price unit (Q96) already breaches the cap in the raw formula
        // ((emaAmm - emaIndex) * WAD / Q96). Use a 3-unit divergence -> raw ~3e18, clamped to +1e18.
        PricePair memory emas = PricePair({ammPrice: uint128(4 * Q96), index: uint128(1 * Q96)});
        int88 rate = referenceFunding.funding(PricePair(0, 0), emas);
        assertEq(int256(rate), MAX_FUNDING_PER_DAY, "reference module did not clamp to +1e18");
    }

    function test_referenceModule_clampsNegativeDivergence() public view {
        PricePair memory emas = PricePair({ammPrice: uint128(1 * Q96), index: uint128(4 * Q96)});
        int88 rate = referenceFunding.funding(PricePair(0, 0), emas);
        assertEq(int256(rate), -MAX_FUNDING_PER_DAY, "reference module did not clamp to -1e18");
    }

    function test_referenceModule_withinCapIsUnchanged() public view {
        // A sub-one-unit divergence stays in spec and must pass through unclamped.
        PricePair memory emas = PricePair({ammPrice: uint128(Q96 / 2), index: 0});
        int88 rate = referenceFunding.funding(PricePair(0, 0), emas);
        assertEq(int256(rate), int256(1e18) / 2, "in-spec rate should be unchanged");
        assertLt(int256(rate), MAX_FUNDING_PER_DAY);
    }

    /* ------------------------------- PerpLogic clamps an out-of-spec module at the trust boundary */

    function test_perpClampsModuleReturningAboveCap() public {
        // Module returns 5x the documented cap; PerpLogic must store at most +1e18.
        _setFundingModule(new OutOfSpecFunding(int88(5 * MAX_FUNDING_PER_DAY)));

        skip(1 hours);
        perp.touch();

        int256 stored = int256(perp.rates().fundingPerDay);
        assertEq(stored, MAX_FUNDING_PER_DAY, "PerpLogic stored an out-of-spec funding rate above the cap");
    }

    function test_perpClampsModuleReturningBelowCap() public {
        _setFundingModule(new OutOfSpecFunding(int88(-7 * MAX_FUNDING_PER_DAY)));

        skip(1 hours);
        perp.touch();

        int256 stored = int256(perp.rates().fundingPerDay);
        assertEq(stored, -MAX_FUNDING_PER_DAY, "PerpLogic stored an out-of-spec funding rate below the cap");
    }

    function test_perpPassesThroughInSpecModuleRate() public {
        int88 inSpec = int88(MAX_FUNDING_PER_DAY / 4);
        _setFundingModule(new OutOfSpecFunding(inSpec));

        skip(1 hours);
        perp.touch();

        assertEq(int256(perp.rates().fundingPerDay), int256(inSpec), "in-spec module rate should pass through");
    }

    function _setFundingModule(IFunding newFunding) internal {
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFundingModule, newFunding));
        skip(perp.timelock());
        perp.setFundingModule(newFunding);
    }
}
