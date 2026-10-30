// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { LibClone } from "solady/src/utils/LibClone.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";

import { Base } from "../Base.sol";

/// @dev Shared helpers for deterministic market creation and deployment wiring checks.
abstract contract PerpFactoryTestBase is Base {
    /// @dev Creates a market owned by `creator` with `PERP_SALT` and checks its predicted addresses and wiring.
    function _createWithSalt(address creator) internal returns (IPerp newPerp) {
        vm.prank(creator);
        newPerp = IPerp(
            perpFactory.createPerp(
                creator, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        (address currency0, address currency1) = _predictCurrencies(creator);
        assertEq(Currency.unwrap(newPerp.currency0()), currency0);
        assertEq(Currency.unwrap(newPerp.currency1()), currency1);
        assertEq(newPerp.owner(), creator);
        assertEq(newPerp.governor(), address(governor));
        assertEq(WithdrawalController(newPerp.withdrawalController()).perp(), address(newPerp));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(newPerp.poolId()), address(newPerp));
    }

    /// @dev The sorted accounting-token clones the factory creates when `caller` uses `PERP_SALT`.
    function _predictCurrencies(address caller) internal view returns (address currency0, address currency1) {
        bytes32 baseSalt = keccak256(abi.encode(caller, PERP_SALT));
        currency0 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 0)), address(perpFactory)
        );
        currency1 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 1)), address(perpFactory)
        );
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);
    }
}
