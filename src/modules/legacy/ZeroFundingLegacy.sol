// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @notice Price pair as laid out by the DEPLOYED build, redeclared locally on
/// purpose. This contract must keep the ABI of the v0.1.0 markets that are
/// live today, and those markets do not track this repo's HEAD - importing
/// the current `PricePair` would silently re-point this module at whatever
/// HEAD's struct becomes.
struct LegacyPricePair {
    uint128 ammPrice;
    uint128 index;
}

/// @title ZeroFundingLegacy
/// @notice Funding module for the LIVE v0.1.0 markets that always returns zero.
///
/// The markets deployed on mainnet run a funding module with no cap: it pays
/// out the raw EMA mark-index spread per day. On the censorship markets that
/// reached tens of percent per day, accruing credits against a side that
/// cannot pay them, which is how those markets ended up with position claims
/// far above the USDC that backs them. Pointing a retiring market at this
/// module stops that accrual dead.
///
/// This is a WIND-DOWN tool, not a fix. Zero funding means the mark price is
/// no longer tethered to the index at all, so only point a market here when it
/// is being retired and its remaining job is to let holders exit. Markets that
/// should keep trading need a real capped module, which arrives with the
/// redeploy.
///
/// ABI COMPATIBILITY IS THE WHOLE POINT. The deployed `PerpLogic.accrue` calls
/// `modules.funding.funding(newSpots, s.emas)` - the TWO argument form,
/// selector `0x87415bfc`. HEAD's `IFunding` takes a third `markPrice`
/// argument (selector `0x0a0185c6`), so HEAD's own `Funding` module is NOT a
/// drop-in for these markets: the call would hit a selector this contract does
/// not expose, revert, and take `accrue` with it - bricking every open,
/// adjust, close and liquidation on that market until another module swap.
/// That is why this contract deliberately does not import `IFunding`, and why
/// `test/unit/modules/ZeroFundingLegacy.t.sol` asserts the selector rather
/// than trusting the signature to stay put.
contract ZeroFundingLegacy {
    /// @notice Funding paid per day per unit of position size, always zero.
    /// @dev Signature and mutability mirror the deployed v0.1.0 `IFunding`.
    ///      Arguments are unnamed because the answer does not depend on them.
    function funding(LegacyPricePair memory, LegacyPricePair memory) external pure returns (int88) {
        return 0;
    }
}
