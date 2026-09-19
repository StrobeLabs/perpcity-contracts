// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {AlreadyInitialized} from "./libraries/Errors.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {POOL_MANAGER} from "./libraries/Constants.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IAccountingToken} from "./interfaces/IAccountingToken.sol";

/// @dev OVERVIEW
/// This contract is a valueless token representing either perp contracts or USD for accounting within perp markets.
/// PerpFactory deploys accounting tokens as minimal proxies using this contract as the implementation.
///
/// @dev BALANCES
/// Accounting tokens are used as currency0 and currency1 in the Uniswap V4 pools backing perp markets. At creation, the
/// token's full lifetime supply is minted directly to the Uniswap V4 PoolManager. In return, the Perp contract receives
/// an equal ERC-6909 claim balance, and subsequent pool operations settle through Uniswap V4 flash accounting.
///
/// @dev INVARIANT
/// Accounting ERC-20 balances should only be held by the PoolManager. Matching ERC-6909 claim balances should be held
/// by the Perp contract. Users should never directly receive accounting tokens or claim balances.
///
/// @dev POOL ACTIONS
/// The Perp contract performs all pool actions on behalf of users and uses the resulting accounting-token deltas as the
/// source of truth for user credits and debts. To help enforce the custody invariant, transfers revert except during
/// the initial mint.

contract AccountingToken is ERC20, IAccountingToken {
    /// @notice The total supply of the accounting token.
    uint256 public constant ACCOUNTING_TOKEN_SUPPLY = type(uint120).max;

    /// @notice Whether the token has been initialized.
    bool public isInitialized;
    /// @notice Thrown when trying to transfer the token.
    error TransferNotAllowed();

    /*//////////////////////////////////////////////////////////////////////////
                                    INITIALIZER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Mints accounting tokens to PoolManager to increase the perp's ERC-6909 balance.
    /// @dev This is called on each perp creation for a perp accounting token and USD accounting token. This can only be
    /// called once for each accounting token's lifetime.
    function initialize(address perp) external override {
        require(!isInitialized, AlreadyInitialized());
        isInitialized = true;

        Currency currency = Currency.wrap(address(this));

        POOL_MANAGER.sync(currency);
        _mint(address(POOL_MANAGER), ACCOUNTING_TOKEN_SUPPLY); // mint ERC-20 tokens to PoolManager
        POOL_MANAGER.mint(perp, currency.toId(), ACCOUNTING_TOKEN_SUPPLY); // mint ERC-6909 tokens to Perp
        POOL_MANAGER.settle();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   ERC20 METADATA
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc ERC20
    function name() public pure override returns (string memory) {
        return "Perp City Accounting Token";
    }

    /// @inheritdoc ERC20
    function symbol() public pure override returns (string memory) {
        return "PCAT";
    }

    /// @inheritdoc ERC20
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc ERC20
    function _beforeTokenTransfer(address from, address, uint256) internal pure override {
        require(from == address(0), TransferNotAllowed());
    }
}
