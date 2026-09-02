// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

address constant HEVM = address(uint160(uint256(keccak256("hevm cheat code"))));

/// @dev Foundry cheatcode interface for Echidna.
interface IHevm {
    function etch(address who, bytes calldata code) external;
    function getCode(string calldata what) external returns (bytes memory);
    function prank(address sender) external;
    function startPrank(address sender) external;
    function stopPrank() external;
    function warp(uint256 timestamp) external;
    function sign(uint256 sk, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 sk) external returns (address);
    function label(address who, string calldata name) external;
    function store(address who, bytes32 slot, bytes32 value) external;
    function load(address who, bytes32 slot) external returns (bytes32);
}

abstract contract Hevm {
    IHevm internal constant hevm = IHevm(HEVM);
}
