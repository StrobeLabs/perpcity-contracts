// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

interface ITwap {
    function getTwap(uint32 twapSecondsAgo) external view returns (uint256);
    function increaseCardinalityNext(uint32 cardinalityNext)
        external
        returns (uint32 cardinalityNextOld, uint32 cardinalityNextNew);
}
