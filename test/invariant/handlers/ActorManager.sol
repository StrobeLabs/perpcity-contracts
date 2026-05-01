// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

contract ActorManager {
    address[] internal _actors;

    constructor(address[] memory initial) {
        for (uint256 i = 0; i < initial.length; i++) {
            _actors.push(initial[i]);
        }
    }

    function pick(uint256 seed) external view returns (address) {
        if (_actors.length == 0) return address(0);
        return _actors[seed % _actors.length];
    }

    function count() external view returns (uint256) {
        return _actors.length;
    }
}
