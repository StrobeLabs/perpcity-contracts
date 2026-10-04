// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

struct FeeAmts {
    uint256 creatorFee;
    uint256 insuranceFee;
    uint256 lpFee;
    uint256 protocolFee;
    uint128 totalFee;
}

struct BandCheck {
    bool armed;
    uint160 preSqrt;
    uint256 sqrtMin;
    uint256 sqrtMax;
}

struct UtilizationInterval {
    uint256 makerCount;
    uint256 totalLongX64;
    uint256 totalShortX64;
    uint256[] posIds;
    uint256[] longX64;
    uint256[] shortX64;
}

struct Log {
    bytes32[] topics;
    bytes data;
    address emitter;
}
