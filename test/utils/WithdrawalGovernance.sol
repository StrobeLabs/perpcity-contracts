// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {WithdrawalConfig} from "../../src/libraries/Structs.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @dev Shared market-governance scaffolding: one OpenZeppelin TimelockController acting as the market
/// governor (proposer = the given address, open executor, self-administered), plus the permissive
/// withdrawal config that keeps pre-existing suites behaving as they did before withdrawal limits existed.
abstract contract WithdrawalGovernance is Test {
    TimelockController public marketGovernor;
    address public timelockProposer;
    uint256 public constant TIMELOCK_DELAY = 2 days;

    /// @dev Permissive default so existing suites behave as they did before withdrawal limits existed.
    function openWithdrawalConfig() internal pure returns (WithdrawalConfig memory) {
        return
            WithdrawalConfig({
                capacity: type(uint128).max, refillPerSecond: type(uint128).max, challengeWindow: 1 hours
            });
    }

    function deployControllerTimelock(address proposer) internal returns (TimelockController tl) {
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        timelockProposer = proposer;
        tl = new TimelockController(TIMELOCK_DELAY, proposers, executors, address(0));
    }

    /// @dev Schedules a call through the governor timelock, waits out the delay, and executes it.
    function executeViaGovernor(address target, bytes memory data) internal {
        bytes32 salt = keccak256(abi.encode(data, block.timestamp));
        vm.prank(timelockProposer);
        marketGovernor.schedule(target, 0, data, bytes32(0), salt, TIMELOCK_DELAY);
        skip(TIMELOCK_DELAY);
        marketGovernor.execute(target, 0, data, bytes32(0), salt);
    }
}
