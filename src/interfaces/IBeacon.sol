// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.25;

interface IBeacon {
    function getData() external returns (uint256 data, uint256 timestamp);

    function updateData(bytes memory proof, bytes memory publicSignals) external;
}
