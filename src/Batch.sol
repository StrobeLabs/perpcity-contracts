// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBatch} from "./interfaces/IBatch.sol";

/// @title Batch
/// @notice See the documentation in {IBatch}.
abstract contract Batch is IBatch {
    /// @inheritdoc IBatch
    /// @dev Non-payable, so `msg.value` is always zero and cannot be reused across the delegatecalls.
    function batch(bytes[] calldata calls) external returns (bytes[] memory results) {
        uint256 count = calls.length;
        results = new bytes[](count);

        for (uint256 i; i < count; ++i) {
            (bool success, bytes memory result) = address(this).delegatecall(calls[i]);

            // Bubble up the revert data of the failed call.
            if (!success) {
                assembly ("memory-safe") {
                    revert(add(result, 32), mload(result))
                }
            }

            results[i] = result;
        }
    }
}
