// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev Stands in for the bound Perp in controller-only suites: exposes the market owner (the controller's
/// guardian, and the recipient of reduced claim amounts) and the market governor. It does not inherit IPerp -
/// the controller only ever reaches the market through those two getters, and implementing the full market
/// surface here would add nothing.
contract MockPerp {
    address public owner;
    address public governor;

    constructor(address owner_, address governor_) {
        owner = owner_;
        governor = governor_;
    }
}
