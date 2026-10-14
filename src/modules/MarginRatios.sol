// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "solady/src/auth/Ownable.sol";

import {IMarginRatios} from "../interfaces/modules/IMarginRatios.sol";

/// @title MarginRatios
/// @notice Schedules and activates delayed maker and taker margin-ratio updates.
contract MarginRatios is IMarginRatios, Ownable {
    /// @notice Thrown when a side's ratios do not satisfy init > liq > backstop.
    error InvalidMarginRatios();

    /// @notice Thrown when the update delay is configured as zero.
    error ZeroDelay();

    /// @notice Thrown when scheduling while the side already has a pending update.
    error UpdateAlreadyPending();

    /// @notice Thrown when executing or cancelling a side with no pending update.
    error NoPendingUpdate();

    /// @notice Thrown when executing a pending update before its activation time.
    error UpdateNotReady();

    /// @notice Emitted when a maker margin-ratio tuple is activated.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    event MakerMarginRatiosSet(Ratios ratios);

    /// @notice Emitted when a taker margin-ratio tuple is activated.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    event TakerMarginRatiosSet(Ratios ratios);

    /// @notice Emitted when a maker margin-ratio tuple is scheduled.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    /// @param executableAt The scheduled activation timestamp in seconds.
    event MakerMarginRatiosScheduled(Ratios ratios, uint48 executableAt);

    /// @notice Emitted when a taker margin-ratio tuple is scheduled.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    /// @param executableAt The scheduled activation timestamp in seconds.
    event TakerMarginRatiosScheduled(Ratios ratios, uint48 executableAt);

    /// @notice Emitted when a maker margin-ratio tuple is cancelled.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    /// @param executableAt The scheduled activation timestamp in seconds.
    event MakerMarginRatiosCancelled(Ratios ratios, uint48 executableAt);

    /// @notice Emitted when a taker margin-ratio tuple is cancelled.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    /// @param executableAt The scheduled activation timestamp in seconds.
    event TakerMarginRatiosCancelled(Ratios ratios, uint48 executableAt);

    /// @notice Emitted when a maker margin-ratio tuple is executed.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    /// @param executableAt The scheduled activation timestamp in seconds.
    event MakerMarginRatiosExecuted(Ratios ratios, uint48 executableAt);

    /// @notice Emitted when a taker margin-ratio tuple is executed.
    /// @param ratios The maker or taker margin-ratio tuple, scaled by 1e6.
    /// @param executableAt The scheduled activation timestamp in seconds.
    event TakerMarginRatiosExecuted(Ratios ratios, uint48 executableAt);

    /// @notice A strictly ordered margin-ratio tuple: initial greater than liquidation greater than backstop.
    /// @param init The initial margin ratio, scaled by 1e6.
    /// @param liq The liquidation margin ratio, scaled by 1e6.
    /// @param backstop The backstop margin ratio, scaled by 1e6.
    struct Ratios {
        uint24 init;
        uint24 liq;
        uint24 backstop;
    }

    /// @notice A complete margin-ratio update awaiting its execution time.
    /// @param ratios The scheduled ratio tuple, scaled by 1e6.
    /// @param executableAt The earliest execution timestamp; zero means no pending update.
    struct PendingRatios {
        Ratios ratios;
        uint48 executableAt;
    }

    /// @notice Delay between scheduling a side tuple and the earliest time it can activate.
    uint48 public immutable UPDATE_DELAY;

    /// @notice The active ratios maker positions are checked against.
    Ratios public makerRatios;
    /// @notice The active ratios taker positions are checked against.
    Ratios public takerRatios;

    /// @notice The maker tuple scheduled to activate after the delay, if any.
    PendingRatios public pendingMakerRatios;
    /// @notice The taker tuple scheduled to activate after the delay, if any.
    PendingRatios public pendingTakerRatios;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Initializes MarginRatios configuration and ownership.
    /// @param owner The initial owner allowed to schedule and cancel margin-ratio updates.
    /// @param updateDelay Nonzero delay each scheduled tuple waits before it can be executed.
    /// @param _makerRatios The maker margin ratios. Example init: 1e6 is 100%, or 1x leverage.
    /// @param _takerRatios The taker margin ratios. Example init: 0.1e6 is 10%, or 10x leverage.
    constructor(address owner, uint48 updateDelay, Ratios memory _makerRatios, Ratios memory _takerRatios) {
        require(updateDelay != 0, ZeroDelay());
        UPDATE_DELAY = updateDelay;
        _initializeOwner(owner);
        _setMakerMarginRatios(_makerRatios);
        _setTakerMarginRatios(_takerRatios);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Cancels the pending maker update without changing the active tuple.
    /// @dev Emits {MakerMarginRatiosCancelled}.
    ///
    /// Requirements:
    /// - The caller must be the module owner.
    /// - A pending update must exist for this side.
    function cancelMakerMarginRatios() external onlyOwner {
        PendingRatios memory pending = pendingMakerRatios;
        require(pending.executableAt != 0, NoPendingUpdate());
        delete pendingMakerRatios;
        emit MakerMarginRatiosCancelled(pending.ratios, pending.executableAt);
    }

    /// @notice Cancels the pending taker update without changing the active tuple.
    /// @dev Emits {TakerMarginRatiosCancelled}.
    ///
    /// Requirements:
    /// - The caller must be the module owner.
    /// - A pending update must exist for this side.
    function cancelTakerMarginRatios() external onlyOwner {
        PendingRatios memory pending = pendingTakerRatios;
        require(pending.executableAt != 0, NoPendingUpdate());
        delete pendingTakerRatios;
        emit TakerMarginRatiosCancelled(pending.ratios, pending.executableAt);
    }

    /// @notice Schedules a complete maker tuple to activate after the update delay.
    /// @dev The ratios must satisfy init > liq > backstop. Reverts while another maker update is pending. Emits
    /// {MakerMarginRatiosScheduled}.
    ///
    /// Requirements:
    /// - The caller must be the module owner.
    /// - No update may already be pending for this side; ratios must satisfy `init > liq > backstop`.
    ///
    /// @param newRatios The new margin-ratio tuple, scaled by 1e6.
    function scheduleMakerMarginRatios(Ratios calldata newRatios) external onlyOwner {
        uint48 executableAt = _schedule(pendingMakerRatios, newRatios);
        emit MakerMarginRatiosScheduled(newRatios, executableAt);
    }

    /// @notice Schedules a complete taker tuple to activate after the update delay.
    /// @dev The ratios must satisfy init > liq > backstop. Reverts while another taker update is pending. Emits
    /// {TakerMarginRatiosScheduled}.
    ///
    /// Requirements:
    /// - The caller must be the module owner.
    /// - No update may already be pending for this side; ratios must satisfy `init > liq > backstop`.
    ///
    /// @param newRatios The new margin-ratio tuple, scaled by 1e6.
    function scheduleTakerMarginRatios(Ratios calldata newRatios) external onlyOwner {
        uint48 executableAt = _schedule(pendingTakerRatios, newRatios);
        emit TakerMarginRatiosScheduled(newRatios, executableAt);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   PERMISSIONLESS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Activates the matured pending maker tuple atomically. Callable by anyone so activation does not
    /// depend on owner availability.
    /// @dev Emits {MakerMarginRatiosExecuted}.
    ///
    /// Requirements:
    /// - The pending update must exist and its delay must have elapsed; anyone may execute it.
    function executeMakerMarginRatios() external {
        PendingRatios memory pending = pendingMakerRatios;
        _checkExecutable(pending);
        delete pendingMakerRatios;
        _setMakerMarginRatios(pending.ratios);
        emit MakerMarginRatiosExecuted(pending.ratios, pending.executableAt);
    }

    /// @notice Activates the matured pending taker tuple atomically. Callable by anyone so activation does not
    /// depend on owner availability.
    /// @dev Emits {TakerMarginRatiosExecuted}.
    ///
    /// Requirements:
    /// - The pending update must exist and its delay must have elapsed; anyone may execute it.
    function executeTakerMarginRatios() external {
        PendingRatios memory pending = pendingTakerRatios;
        _checkExecutable(pending);
        delete pendingTakerRatios;
        _setTakerMarginRatios(pending.ratios);
        emit TakerMarginRatiosExecuted(pending.ratios, pending.executableAt);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MODULE INTERFACE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IMarginRatios
    function makerMarginRatios() external view override returns (uint24 init, uint24 liq, uint24 backstop) {
        return (makerRatios.init, makerRatios.liq, makerRatios.backstop);
    }

    /// @inheritdoc IMarginRatios
    function takerMarginRatios() external view override returns (uint24 init, uint24 liq, uint24 backstop) {
        return (takerRatios.init, takerRatios.liq, takerRatios.backstop);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Requires a pending margin-ratio update whose delay has elapsed.
    /// @param pending The scheduled margin-ratio update.
    function _checkExecutable(PendingRatios memory pending) internal view {
        require(pending.executableAt != 0, NoPendingUpdate());
        require(block.timestamp >= pending.executableAt, UpdateNotReady());
    }

    /// @dev Requires strictly ordered initial, liquidation, and backstop margin ratios.
    /// @param ratios The margin-ratio tuple, scaled by 1e6.
    function _checkOrdering(Ratios memory ratios) internal pure {
        require(ratios.init > ratios.liq && ratios.liq > ratios.backstop, InvalidMarginRatios());
    }

    /// @dev Validates and records a new ratio update, reverting if another update is already pending.
    /// @param pending The scheduled margin-ratio update.
    /// @param newRatios The new margin-ratio tuple, scaled by 1e6.
    /// @return executableAt The earliest execution timestamp in seconds.
    function _schedule(PendingRatios storage pending, Ratios calldata newRatios)
        internal
        returns (uint48 executableAt)
    {
        _checkOrdering(newRatios);
        require(pending.executableAt == 0, UpdateAlreadyPending());
        executableAt = uint48(block.timestamp) + UPDATE_DELAY;
        pending.ratios = newRatios;
        pending.executableAt = executableAt;
    }

    /// @dev Validates and activates the maker margin-ratio tuple.
    /// @param newRatios The new margin-ratio tuple, scaled by 1e6.
    function _setMakerMarginRatios(Ratios memory newRatios) internal {
        _checkOrdering(newRatios);
        makerRatios = newRatios;
        emit MakerMarginRatiosSet(newRatios);
    }

    /// @dev Validates and activates the taker margin-ratio tuple.
    /// @param newRatios The new margin-ratio tuple, scaled by 1e6.
    function _setTakerMarginRatios(Ratios memory newRatios) internal {
        _checkOrdering(newRatios);
        takerRatios = newRatios;
        emit TakerMarginRatiosSet(newRatios);
    }
}
