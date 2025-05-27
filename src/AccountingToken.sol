// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract AccountingToken is ERC20 {
    constructor(uint256 initialSupply) ERC20("Perp City Accounting Token", "PCACC") {
        _mint(msg.sender, initialSupply);
    }
}
