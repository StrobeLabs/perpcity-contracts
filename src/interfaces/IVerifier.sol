// SPDX-License-Identifier: MIT
pragma solidity >=0.8.25;

interface IVerifier {
    function verify(bytes memory proof, bytes memory publicSignals) external view returns (bool);
}
