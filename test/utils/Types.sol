// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @notice Ids of the default positions, recorded by the Base helpers that open them.
struct PosIds {
    uint256 maker1;
    uint256 maker2;
    uint256 taker1;
    uint256 taker2;
}

/// @notice Test participants. Every market created through Base may spend their USDC.
struct Users {
    /// @dev Malicious or unauthorized caller.
    address attacker;
    /// @dev Backstops unhealthy positions and pays the backstop margin.
    address backstopper;
    /// @dev Donates USDC to markets.
    address donor;
    /// @dev Receives collected fees and claimed surplus.
    address feeRecipient;
    /// @dev Receives liquidation fees.
    address liquidationFeeRecipient;
    /// @dev Liquidates unhealthy positions.
    address liquidator;
    /// @dev Opens and holds the default maker 1 position.
    address maker1;
    /// @dev Opens and holds the default maker 2 position.
    address maker2;
    /// @dev Owns the core contracts and the default modules, and proposes market-governor operations.
    address owner;
    /// @dev Owns the markets created through Base.
    address perpOwner;
    /// @dev Receives backstopped positions.
    address positionRecipient;
    /// @dev Opens and holds the default taker 1 (long) position.
    address taker1;
    /// @dev Opens and holds the default taker 2 (short) position.
    address taker2;
}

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
