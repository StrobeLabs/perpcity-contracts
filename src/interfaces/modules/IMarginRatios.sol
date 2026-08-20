// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev OVERVIEW
/// This is the interface that MarginRatios modules must implement.
///
/// @dev MARGIN RATIOS
/// Margin ratios are the risk thresholds that positions are checked against at various stages of their lifecycle. They
/// are all denominated in 1e6 and are applied to position equity divided by position value.
/// * init: The minimum initial margin ratio.
/// * liq: The margin ratio at which the position is liquidatable.
/// * backstop: The margin ratio at which the position can be backstopped.
///
/// @dev SNAPSHOT SEMANTICS
/// Perp reads these ratios only when a position's risk profile is created: maker open, taker open, and maker-to-taker
/// conversion. The returned values are stored on the position, and every later health, liquidation, and backstop check
/// uses the stored snapshot — exposure-changing adjustments do not resample the module. Ratio changes (including
/// swapping the module) therefore apply only to positions opened or converted afterwards; outstanding positions keep
/// their recorded tiers even when they enlarge exposure. Modules that vary ratios dynamically (e.g. by OI skew or
/// utilization tiers) cannot enforce live tiers on outstanding positions and must be designed for these semantics.
///
/// @dev GUIDELINES
/// For both makers and takers, backstop < liq < init. It is recommended that maker ratios are set more conservatively
/// than taker ratios.
///
/// The taker liq ratio must budget for the costs a forced close realizes from position margin: liquidation eligibility
/// subtracts only the explicit liquidation fee, while the close itself additionally charges swap fees (LP + protocol +
/// creator + insurance) on the closed volume and realizes slippage. Set taker liq comfortably above the liquidation-fee
/// rate plus the market's total swap-fee rate plus a slippage allowance; a ratio at or below those closing costs lets
/// boundary liquidations realize bad debt.

interface IMarginRatios {
    /// @notice Thrown when a side's ratios do not satisfy init > liq > backstop.
    error InvalidMarginRatios();

    /// @notice Emitted when the maker margin ratios are set.
    event MakerMarginRatiosSet(uint24 init, uint24 liq, uint24 backstop);
    /// @notice Emitted when the taker margin ratios are set.
    event TakerMarginRatiosSet(uint24 init, uint24 liq, uint24 backstop);

    /// @notice Returns the minimum initial margin ratio for maker positions, scaled by 1e6.
    function makerInitRatio() external view returns (uint24);

    /// @notice Returns the margin ratio at which maker positions are liquidatable, scaled by 1e6.
    function makerLiqRatio() external view returns (uint24);

    /// @notice Returns the margin ratio below which maker positions can be backstopped, scaled by 1e6.
    function makerBackstopRatio() external view returns (uint24);

    /// @notice Returns the minimum initial margin ratio for taker positions, scaled by 1e6.
    function takerInitRatio() external view returns (uint24);

    /// @notice Returns the margin ratio at which taker positions are liquidatable, scaled by 1e6.
    function takerLiqRatio() external view returns (uint24);

    /// @notice Returns the margin ratio below which taker positions can be backstopped, scaled by 1e6.
    function takerBackstopRatio() external view returns (uint24);

    /// @notice Returns the margin ratios maker positions are checked against.
    /// @dev All margin ratios are scaled by 1e6.
    /// @return init The minimum initial margin ratio.
    /// @return liq The margin ratio at which the position is liquidatable.
    /// @return backstop The margin ratio below which the position can be backstopped.
    function makerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop);

    /// @notice Returns the margin ratios taker positions are checked against.
    /// @dev All margin ratios are scaled by 1e6.
    /// @return init The minimum initial margin ratio.
    /// @return liq The margin ratio at which the position is liquidatable.
    /// @return backstop The margin ratio below which the position can be backstopped.
    function takerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop);
}
