// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

address constant HEVM = address(uint160(uint256(keccak256("hevm cheat code"))));

interface IHevm {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }

    function etch(address who, bytes calldata code) external;
    function prank(address sender) external;
    function startPrank(address sender) external;
    function stopPrank() external;
    function warp(uint256 timestamp) external;
    function sign(uint256 sk, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 sk) external returns (address);
    function label(address who, string calldata name) external;
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory logs);
}

abstract contract Hevm {
    IHevm internal constant hevm = IHevm(HEVM);
}
