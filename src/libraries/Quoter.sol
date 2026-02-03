// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title Quoter
/// @notice Library for parsing data from revert reasons so that accurate data about transaction outcomes can be
/// obtained without changing state
library Quoter {
    /* ERRORS */

    /// @notice Thrown when state change is not desired on opening a position. This should be caught by a try-catch
    /// @param perpDelta The movement of perp contracts during the transaction
    /// @param usdDelta The movement of usd during the transaction
    error OpenQuote(int256 perpDelta, int256 usdDelta);

    /// @notice Thrown when state change is not desired on closing a position. This should be caught by a try-catch
    /// @param pnl The pnl of the position at close
    /// @param funding The funding payment of the position at close
    /// @param netMargin The margin of the position after pnl, funding, and fees
    /// @param wasLiquidated Whether the position was liquidated by the close call
    error CloseQuote(int256 pnl, int256 funding, int256 netMargin, bool wasLiquidated, uint256 notional);

    /// @notice Thrown when quoting a swap without changing state. This should be caught by a try-catch
    /// @param perpDelta The movement of perp contracts during the swap
    /// @param usdDelta The movement of usd during the swap
    error SwapQuote(int256 perpDelta, int256 usdDelta);

    /// @notice Thrown when quoting two sequential swaps without changing state
    /// @param perpDelta1 The movement of perp contracts during the first swap
    /// @param usdDelta1 The movement of usd during the first swap
    /// @param perpDelta2 The movement of perp contracts during the second swap
    /// @param usdDelta2 The movement of usd during the second swap
    error TwoSwapsQuote(int256 perpDelta1, int256 usdDelta1, int256 perpDelta2, int256 usdDelta2);

    /* FUNCTIONS */

    /// @notice Parses the reason for a revert and returns the data in it
    /// @dev If the error is not RevertOpenQuote, then the original transaction would have failed
    /// @param reason The reason for the revert
    /// @return unexpectedReason The reason for the revert if not OpenQuote
    /// @return perpDelta The movement of perp contracts during the transaction
    /// @return usdDelta The movement of usd during the transaction
    function parseOpen(bytes memory reason)
        internal
        pure
        returns (bytes memory unexpectedReason, int256 perpDelta, int256 usdDelta)
    {
        if (parseSelector(reason) != OpenQuote.selector) return (reason, 0, 0);
        unexpectedReason = "";

        // reason -> reason+0x1f is the length of the reason string
        // reason+0x20 -> reason+0x23 is the selector
        // reason+0x24 -> reason+0x43 is perpDelta
        // reason+0x44 -> reason+0x63 is usdDelta
        assembly ("memory-safe") {
            perpDelta := mload(add(reason, 0x24))
            usdDelta := mload(add(reason, 0x44))
        }
    }

    /// @notice Parses the reason for a revert and returns the data in it
    /// @dev If the error is not RevertCloseQuote, then the original transaction would have failed
    /// @param reason The reason for the revert
    /// @return unexpectedReason The reason for the revert if not CloseQuote
    /// @return pnl The pnl of the position at close
    /// @return funding The funding payment of the position at close
    /// @return netMargin The margin of the position after pnl, funding, and fees
    /// @return wasLiquidated Whether the position was liquidated by the close call
    /// @return notional The notional value of the position at close
    function parseClose(bytes memory reason)
        internal
        pure
        returns (
            bytes memory unexpectedReason,
            int256 pnl,
            int256 funding,
            int256 netMargin,
            bool wasLiquidated,
            uint256 notional
        )
    {
        if (parseSelector(reason) != CloseQuote.selector) return (reason, 0, 0, 0, false, 0);
        unexpectedReason = "";

        // reason -> reason+0x1f is the length of the reason string
        // reason+0x20 -> reason+0x23 is the selector
        // reason+0x24 -> reason+0x43 is pnl
        // reason+0x44 -> reason+0x63 is funding
        // reason+0x64 -> reason+0x83 is netMargin
        // reason+0x84 -> reason+0xa3 is wasLiquidated
        // reason+0xa4 -> reason+0xc3 is notional
        assembly ("memory-safe") {
            pnl := mload(add(reason, 0x24))
            funding := mload(add(reason, 0x44))
            netMargin := mload(add(reason, 0x64))
            wasLiquidated := mload(add(reason, 0x84))
            notional := mload(add(reason, 0xa4))
        }
    }

    /// @notice Parses the reason for a revert and returns the swap deltas
    /// @dev If the error is not SwapQuote, then the original transaction would have failed
    /// @param reason The reason for the revert
    /// @return unexpectedReason The reason for the revert if not SwapQuote
    /// @return perpDelta The movement of perp contracts during the swap
    /// @return usdDelta The movement of usd during the swap
    function parseSwap(bytes memory reason)
        internal
        pure
        returns (bytes memory unexpectedReason, int256 perpDelta, int256 usdDelta)
    {
        if (parseSelector(reason) != SwapQuote.selector) return (reason, 0, 0);
        unexpectedReason = "";

        // reason -> reason+0x1f is the length of the reason string
        // reason+0x20 -> reason+0x23 is the selector
        // reason+0x24 -> reason+0x43 is perpDelta
        // reason+0x44 -> reason+0x63 is usdDelta
        assembly ("memory-safe") {
            perpDelta := mload(add(reason, 0x24))
            usdDelta := mload(add(reason, 0x44))
        }
    }

    /// @notice Parses the reason for a revert and returns the two swap deltas
    /// @dev If the error is not TwoSwapsQuote, then the original transaction would have failed
    /// @param reason The reason for the revert
    /// @return unexpectedReason The reason for the revert if not TwoSwapsQuote
    /// @return perpDelta1 The movement of perp contracts during the first swap
    /// @return usdDelta1 The movement of usd during the first swap
    /// @return perpDelta2 The movement of perp contracts during the second swap
    /// @return usdDelta2 The movement of usd during the second swap
    function parseTwoSwaps(bytes memory reason)
        internal
        pure
        returns (
            bytes memory unexpectedReason,
            int256 perpDelta1,
            int256 usdDelta1,
            int256 perpDelta2,
            int256 usdDelta2
        )
    {
        if (parseSelector(reason) != TwoSwapsQuote.selector) return (reason, 0, 0, 0, 0);
        unexpectedReason = "";

        // reason -> reason+0x1f is the length of the reason string
        // reason+0x20 -> reason+0x23 is the selector
        // reason+0x24 -> reason+0x43 is perpDelta1
        // reason+0x44 -> reason+0x63 is usdDelta1
        // reason+0x64 -> reason+0x83 is perpDelta2
        // reason+0x84 -> reason+0xa3 is usdDelta2
        assembly ("memory-safe") {
            perpDelta1 := mload(add(reason, 0x24))
            usdDelta1 := mload(add(reason, 0x44))
            perpDelta2 := mload(add(reason, 0x64))
            usdDelta2 := mload(add(reason, 0x84))
        }
    }

    /// @notice Parses the selector from the reason for a revert
    /// @param reason The reason for the revert
    /// @return selector The selector from the reason
    function parseSelector(bytes memory reason) internal pure returns (bytes4 selector) {
        // reason -> reason+0x1f is the length of the reason string
        // reason+0x20 -> reason+0x23 is the selector
        assembly ("memory-safe") {
            selector := mload(add(reason, 0x20))
        }
    }
}
