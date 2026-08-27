// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

abstract contract Constants is Test {
    address internal immutable BINDER = makeAddr("binder");
    uint64 internal constant EXPIRE_AFTER = 30 days;
    uint32 internal constant LATENCY = 24 hours;
}
