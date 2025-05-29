// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

contract PerpRegistry is Ownable {
    uint256 public nextPerpId;
    mapping(uint256 perpId => address perp) public perps;

    constructor(address _owner) Ownable(_owner) {}

    function registerPerp(address perp) external onlyOwner {
        perps[nextPerpId] = perp;
        nextPerpId++;
    }

    function removePerp(uint256 perpId) external onlyOwner {
        delete perps[perpId];
    }
}
