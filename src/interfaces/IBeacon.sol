// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

interface IBeacon {
    event DataUpdated(uint256 data);

    error ProofAlreadyUsed(bytes proof, bytes publicSignals);
    error InvalidProof(bytes proof, bytes publicSignals);

    function getData() external returns (uint256 data, uint256 timestamp);
    function updateData(bytes calldata proof, bytes calldata publicSignals) external;
}
