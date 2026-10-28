// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { ERC20 } from "solady/src/tokens/ERC20.sol";

import { IAccountingToken } from "./interfaces/IAccountingToken.sol";
import { POOL_MANAGER } from "./libraries/Constants.sol";
import { Errors } from "./libraries/Errors.sol";

/// @title AccountingToken
/// @notice See the documentation in {IAccountingToken}.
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

    /// @inheritdoc IAccountingToken
    function initialize(address perp) external override {
        require(!isInitialized, Errors.AlreadyInitialized());
        isInitialized = true;

        Currency currency = Currency.wrap(address(this));

        POOL_MANAGER.sync(currency);
        _mint(address(POOL_MANAGER), ACCOUNTING_TOKEN_SUPPLY);
        POOL_MANAGER.mint(perp, currency.toId(), ACCOUNTING_TOKEN_SUPPLY);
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
