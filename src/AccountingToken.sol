// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {POOL_MANAGER} from "./libraries/Constants.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IAccountingToken} from "./interfaces/IAccountingToken.sol";

/// @title AccountingToken
/// @notice A valueless token representing either perp contracts or usd, only held by Uniswap PoolManager
contract AccountingToken is ERC20, IAccountingToken {
    /// @notice The total supply of the accounting token
    uint256 public constant ACCOUNTING_TOKEN_SUPPLY = type(uint120).max;

    /// @notice Whether the token has been initialized
    bool public isInitialized;

    /// @notice Thrown when trying to initialize a token that has already been initialized
    error AlreadyInitialized();
    /// @notice Thrown when trying to transfer the token
    error TransferNotAllowed();

    /// @notice Mints accounting tokens to `PoolManager` to increase perp's ERC6909 balance
    /// @dev This is called on each perp creation for a perp accounting token and usd accounting token
    /// This can only be called once for each accounting token's lifetime
    function initialize(address perp) external {
        require(!isInitialized, AlreadyInitialized());
        isInitialized = true;

        // wrap this token address into a Uniswap Currency
        Currency currency = Currency.wrap(address(this));

        // sync must be called before any tokens are sent into PoolManager
        // it writes current balance of specified currency to transient storage in PoolManager
        POOL_MANAGER.sync(currency);

        // mint amountToMint accounting tokens to the PoolManager, increasing the delta by amountToMint
        _mint(address(POOL_MANAGER), ACCOUNTING_TOKEN_SUPPLY);

        // use up the positive delta to mint amountToMint ERC6909 tokens to perp
        POOL_MANAGER.mint(perp, currency.toId(), ACCOUNTING_TOKEN_SUPPLY);

        // ensure the delta is settled in PoolManager
        POOL_MANAGER.settle();
    }

    /// @inheritdoc ERC20
    function name() public pure override returns (string memory) {
        return "Perp City Accounting Token";
    }

    /// @inheritdoc ERC20
    function symbol() public pure override returns (string memory) {
        return "PCACC";
    }

    /// @inheritdoc ERC20
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @inheritdoc ERC20
    function _beforeTokenTransfer(address from, address, uint256) internal pure override {
        require(from == address(0), TransferNotAllowed());
    }
}
