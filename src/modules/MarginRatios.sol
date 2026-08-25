// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IMarginRatios} from "../interfaces/modules/IMarginRatios.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

/// @title MarginRatios
/// @notice Margin ratios module with owner-configurable risk parameters, kept separately for makers and takers.
/// @dev For each side, the ratios must satisfy init > liq > backstop: a position must be opened healthier than the
/// point where it becomes liquidatable, and backstopping is reserved for positions that have deteriorated past
/// liquidation. Each side's ratios are updated atomically so the invariant can never break transiently. Note that
/// Perp snapshots these ratios when a position's risk profile is created, so updates only apply to positions opened
/// or converted afterwards (see IMarginRatios).
contract MarginRatios is IMarginRatios, Ownable {
    /// @notice Thrown when a side's ratios do not satisfy init > liq > backstop.
    error InvalidMarginRatios();

    event MakerMarginRatiosSet(uint24 init, uint24 liq, uint24 backstop);
    event TakerMarginRatiosSet(uint24 init, uint24 liq, uint24 backstop);

    /// @notice The minimum initial margin ratio for maker positions, scaled by 1e6.
    uint24 public makerInitRatio;
    /// @notice The margin ratio at which maker positions are liquidatable, scaled by 1e6.
    uint24 public makerLiqRatio;
    /// @notice The margin ratio below which maker positions can be backstopped, scaled by 1e6.
    uint24 public makerBackstopRatio;

    /// @notice The minimum initial margin ratio for taker positions, scaled by 1e6.
    uint24 public takerInitRatio;
    /// @notice The margin ratio at which taker positions are liquidatable, scaled by 1e6.
    uint24 public takerLiqRatio;
    /// @notice The margin ratio below which taker positions can be backstopped, scaled by 1e6.
    uint24 public takerBackstopRatio;

    /// @param owner The initial owner allowed to update the margin ratios.
    /// @param makerInit The maker initial margin ratio, scaled by 1e6. Example: 1e6 is 100%, or 1x leverage.
    /// @param makerLiq The maker liquidation margin ratio, scaled by 1e6.
    /// @param makerBackstop The maker backstop margin ratio, scaled by 1e6.
    /// @param takerInit The taker initial margin ratio, scaled by 1e6. Example: 0.1e6 is 10%, or 10x leverage.
    /// @param takerLiq The taker liquidation margin ratio, scaled by 1e6.
    /// @param takerBackstop The taker backstop margin ratio, scaled by 1e6.
    constructor(
        address owner,
        uint24 makerInit,
        uint24 makerLiq,
        uint24 makerBackstop,
        uint24 takerInit,
        uint24 takerLiq,
        uint24 takerBackstop
    ) {
        _initializeOwner(owner);
        _setMakerMarginRatios(makerInit, makerLiq, makerBackstop);
        _setTakerMarginRatios(takerInit, takerLiq, takerBackstop);
    }

    /// @notice Sets the margin ratios maker positions are checked against.
    /// @dev The ratios must satisfy init > liq > backstop.
    function setMakerMarginRatios(uint24 newInit, uint24 newLiq, uint24 newBackstop) external onlyOwner {
        _setMakerMarginRatios(newInit, newLiq, newBackstop);
    }

    /// @notice Sets the margin ratios taker positions are checked against.
    /// @dev The ratios must satisfy init > liq > backstop.
    function setTakerMarginRatios(uint24 newInit, uint24 newLiq, uint24 newBackstop) external onlyOwner {
        _setTakerMarginRatios(newInit, newLiq, newBackstop);
    }

    /// @inheritdoc IMarginRatios
    function makerMarginRatios() external view override returns (uint24 init, uint24 liq, uint24 backstop) {
        return (makerInitRatio, makerLiqRatio, makerBackstopRatio);
    }

    /// @inheritdoc IMarginRatios
    function takerMarginRatios() external view override returns (uint24 init, uint24 liq, uint24 backstop) {
        return (takerInitRatio, takerLiqRatio, takerBackstopRatio);
    }

    function _setMakerMarginRatios(uint24 newInit, uint24 newLiq, uint24 newBackstop) internal {
        require(newInit > newLiq && newLiq > newBackstop, InvalidMarginRatios());
        (makerInitRatio, makerLiqRatio, makerBackstopRatio) = (newInit, newLiq, newBackstop);
        emit MakerMarginRatiosSet(newInit, newLiq, newBackstop);
    }

    function _setTakerMarginRatios(uint24 newInit, uint24 newLiq, uint24 newBackstop) internal {
        require(newInit > newLiq && newLiq > newBackstop, InvalidMarginRatios());
        (takerInitRatio, takerLiqRatio, takerBackstopRatio) = (newInit, newLiq, newBackstop);
        emit TakerMarginRatiosSet(newInit, newLiq, newBackstop);
    }
}
