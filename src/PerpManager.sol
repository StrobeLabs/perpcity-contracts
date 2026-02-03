// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {UnlockCallback} from "./UnlockCallback.sol";
import {IPerpManager} from "./interfaces/IPerpManager.sol";
import {IFees} from "./interfaces/modules/IFees.sol";
import {ILockupPeriod} from "./interfaces/modules/ILockupPeriod.sol";
import {IMarginRatios} from "./interfaces/modules/IMarginRatios.sol";
import {ISqrtPriceImpactLimit} from "./interfaces/modules/ISqrtPriceImpactLimit.sol";
import {POOL_MANAGER, SCALE_1E6, USDC, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96} from "./libraries/Constants.sol";
import {PerpLogic} from "./libraries/PerpLogic.sol";
import {Quoter} from "./libraries/Quoter.sol";
import {UniV4Router as Router} from "./libraries/UniV4Router.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IBeaconRegistry} from "@strobe/beacons/src/interfaces/IBeaconRegistry.sol";
import {TwAvg} from "@strobe/beacons/src/libraries/TwAvg.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {console2} from "forge-std/console2.sol";

/// @title PerpManager
/// @notice Manages state for all perp
contract PerpManager is IPerpManager, UnlockCallback, ERC721, Ownable {
    /* CONSTANTS */

    /// @notice The maximum possible protocol fee, scaled by 1e6
    uint24 public constant MAX_PROTOCOL_FEE = 0.05e6;

    /// @notice The name of ERC721 collection representing positions
    string public constant ERC721_NAME = "Perp City Positions";
    /// @notice The symbol of ERC721 collection representing positions
    string public constant ERC721_SYMBOL = "PERPCITY";
    /// @notice The token URI of all positions
    string public constant ERC721_URI = "";

    /* IMMUTABLES */

    /// @notice The address of the beacon registry
    IBeaconRegistry public immutable BEACON_REGISTRY;

    /* STORAGE */

    /// @notice A mapping containing registered fee module addresses
    mapping(IFees => bool) public isFeesRegistered;
    /// @notice A mapping containing registered margin ratios module addresses
    mapping(IMarginRatios => bool) public isMarginRatiosRegistered;
    /// @notice A mapping containing registered lockup period module addresses
    mapping(ILockupPeriod => bool) public isLockupPeriodRegistered;
    /// @notice A mapping containing registered sqrt price impact limit module addresses
    mapping(ISqrtPriceImpactLimit => bool) public isSqrtPriceImpactLimitRegistered;

    /// @notice The configuration specified for every perp created
    /// @dev values are not modified after creations
    mapping(PoolId => PerpConfig) public cfgs;
    /// @notice The state of every perp created
    /// @dev values are modified on every action
    mapping(PoolId => PerpState) private states;

    /// @notice The positions across all perps created
    mapping(uint256 => Position) public positions;
    /// @notice The next position ID to use
    uint256 public nextPosId;

    /// @notice The protocol fee, scaled by 1e6
    uint24 public protocolFee;

    /* CONSTRUCTOR */

    /// @notice Instantiates the PerpManager
    /// @param owner The address of the owner who can register modules and set the protocol fee
    constructor(address owner, IBeaconRegistry beaconRegistry) {
        _initializeOwner(owner);
        BEACON_REGISTRY = beaconRegistry;
        nextPosId = 1;
    }

    /* PERP FUNCTIONS */

    /// @notice Creates a new perp
    /// @param params The parameters for creating the perp
    /// @return perpId The ID of the new perp
    function createPerp(CreatePerpParams calldata params) external returns (PoolId perpId) {
        if (!BEACON_REGISTRY.isBeaconRegistered(IBeacon(params.beacon))) revert BeaconNotRegistered();
        if (!isFeesRegistered[params.fees]) revert FeesNotRegistered();
        if (!isMarginRatiosRegistered[params.marginRatios]) revert MarginRatiosNotRegistered();
        if (!isLockupPeriodRegistered[params.lockupPeriod]) revert LockupPeriodNotRegistered();
        if (!isSqrtPriceImpactLimitRegistered[params.sqrtPriceImpactLimit]) revert SqrtPriceImpactLimitNotRegistered();

        perpId = PerpLogic.createPerp(cfgs, states, params);
    }

    /// @notice Opens a maker position
    /// @param perpId The ID of the perp to open the position in
    /// @param params The parameters for opening the position
    /// @return posId The ID of the new maker position
    function openMakerPos(PoolId perpId, OpenMakerPositionParams calldata params) external returns (uint256 posId) {
        if (cfgs[perpId].creator == address(0)) revert PerpDoesNotExist();
        posId = nextPosId++;
        _mint(params.holder, posId);
        positions[posId] =
            PerpLogic.openPos(cfgs[perpId], states[perpId], protocolFee, posId, abi.encode(params), true, false);
    }

    /// @notice Opens a taker position
    /// @param perpId The ID of the perp to open the position in
    /// @param params The parameters for opening the position
    /// @return posId The ID of the new taker position
    function openTakerPos(PoolId perpId, OpenTakerPositionParams calldata params) external returns (uint256 posId) {
        if (cfgs[perpId].creator == address(0)) revert PerpDoesNotExist();
        posId = nextPosId++;
        _mint(params.holder, posId);
        positions[posId] =
            PerpLogic.openPos(cfgs[perpId], states[perpId], protocolFee, posId, abi.encode(params), false, false);
    }

    /// @notice Adjusts the notional size of an open taker position
    /// @param params The parameters for adjusting the notional size
    function adjustNotional(AdjustNotionalParams calldata params) external {
        uint256 posId = params.posId;
        console2.log("caller: %s", msg.sender);
        console2.log("owner: %s", ownerOf(posId));
        console2.log("isApprovedOrOwner(msg.sender): %s", _isApprovedOrOwner(msg.sender, posId));
        console2.log("isApprovedOrOwner(address(0)): %s", _isApprovedOrOwner(address(0), posId));
        
        if (!_isApprovedOrOwner(msg.sender, posId)) revert InvalidCaller();
        PoolId perpId = positions[posId].perpId;

        // Steps 1-11: do the adjustment (swap, fees, state updates)
        PerpLogic.adjustNotional(cfgs[perpId], states[perpId], positions[posId], params, protocolFee);
        console2.log("adjustNotional in perplogic done");

        // Step 12: simulate closing to get notional value
        ClosePositionParams memory closeParams = ClosePositionParams(posId, 0, 0, type(uint128).max);
        try PerpLogic.closePosition(
            cfgs[perpId], states[perpId], positions[posId], ownerOf(posId), closeParams, true
        ) {}
        catch (bytes memory reason) {
            (bytes memory unexpectedReason,,,, bool wasLiquidated, uint256 notional) = Quoter.parseClose(reason);

            if (unexpectedReason.length > 0) revert("close simulation fails");

            // Step 13: calculate and check margin ratio
            // if (notional == 0) revert ZeroNotional();
            Position storage pos = positions[posId];
            uint256 mr = pos.margin * SCALE_1E6 / notional;
            console2.log("mr:", mr);
            console2.log("pos.margin: %6e", pos.margin);
            console2.log("notional: %6e", notional);
            console2.log("pos.marginRatios.min:", pos.marginRatios.min);
            console2.log("pos.marginRatios.max:", pos.marginRatios.max);
            if (mr < pos.marginRatios.min || mr > pos.marginRatios.max) revert InvalidMarginRatio();
        }
    }

    /// @notice Adds or subtracts margin from an open position
    /// @param params The parameters for adjusting the margin
    function adjustMargin(AdjustMarginParams calldata params) external {
        uint256 posId = params.posId;
        if (!_isApprovedOrOwner(msg.sender, posId)) revert InvalidCaller();
        PoolId perpId = positions[posId].perpId;

        // params are minimized / maximized where possible to ensure no reverts
        ClosePositionParams memory closeParams = ClosePositionParams(posId, 0, 0, type(uint128).max);
        try PerpLogic.closePosition(
            cfgs[perpId], states[perpId], positions[posId], ownerOf(posId), closeParams, true
        ) {}
        catch (bytes memory reason) {
            (
                bytes memory unexpectedReason,
                int256 pnl,
                int256 funding,
                int256 netMargin,
                bool wasLiquidated,
                uint256 notional
            ) = Quoter.parseClose(reason);

            // TODO: replace with actual error
            if (unexpectedReason.length > 0) revert("close fails");

            PerpLogic.adjustMargin(
                cfgs[perpId], states[perpId], positions[posId], ownerOf(posId), params, netMargin, notional
            );
        }
    }

    /// @notice Closes an open position
    /// @param params The parameters for closing the position
    function closePosition(ClosePositionParams calldata params) external {
        address holder = ownerOf(params.posId);
        PoolId perpId = positions[params.posId].perpId;
        (bool liquidated, bool partialClose) =
            PerpLogic.closePosition(cfgs[perpId], states[perpId], positions[params.posId], holder, params, false);
        if (!_isApprovedOrOwner(msg.sender, params.posId) && !liquidated) revert InvalidCaller();
        if (!partialClose) {
            _burn(params.posId);
            delete positions[params.posId];
        }
    }

    /// @notice Increases the cardinality cap for a perp
    /// @param perpId The ID of the perp to increase the cardinality cap for
    /// @param cardinalityCap The new cardinality cap
    function increaseCardinalityCap(PoolId perpId, uint16 cardinalityCap) external {
        TwAvg.increaseCardinalityCap(states[perpId].twAvg, cardinalityCap);
    }

    /* MODULE FUNCTIONS */

    /// @notice Registers a fees module
    /// @param feesModule The fees module to register
    function registerFeesModule(IFees feesModule) external onlyOwner {
        isFeesRegistered[feesModule] = true;
        emit FeesModuleRegistered(feesModule);
    }

    /// @notice Registers a margin ratios module
    /// @param marginRatiosModule The margin ratios module to register
    function registerMarginRatiosModule(IMarginRatios marginRatiosModule) external onlyOwner {
        isMarginRatiosRegistered[marginRatiosModule] = true;
        emit MarginRatiosModuleRegistered(marginRatiosModule);
    }

    /// @notice Registers a lockup period module
    /// @param lockupPeriodModule The lockup period module to register
    function registerLockupPeriodModule(ILockupPeriod lockupPeriodModule) external onlyOwner {
        isLockupPeriodRegistered[lockupPeriodModule] = true;
        emit LockupPeriodModuleRegistered(lockupPeriodModule);
    }

    /// @notice Registers a sqrt price impact limit module
    /// @param sqrtPriceImpactLimitModule The sqrt price impact limit module to register
    function registerSqrtPriceImpactLimitModule(ISqrtPriceImpactLimit sqrtPriceImpactLimitModule) external onlyOwner {
        isSqrtPriceImpactLimitRegistered[sqrtPriceImpactLimitModule] = true;
        emit SqrtPriceImpactLimitModuleRegistered(sqrtPriceImpactLimitModule);
    }

    /* PROTOCOL FEE FUNCTIONS */

    /// @notice Sets the protocol fee
    /// @param newProtocolFee The new protocol fee, scaled by 1e6
    function setProtocolFee(uint24 newProtocolFee) external onlyOwner {
        if (newProtocolFee > MAX_PROTOCOL_FEE) revert FeeTooLarge();
        protocolFee = newProtocolFee;
    }

    /// @notice Collects the accumulated protocol fees
    /// @param recipient The address to receive the protocol fees
    function collectProtocolFees(address recipient) external onlyOwner {
        uint256 claimableProtocolFees = SafeTransferLib.balanceOf(USDC, address(this));
        SafeTransferLib.safeTransfer(USDC, recipient, claimableProtocolFees);
    }

    /* ERC721 POSITION METADATA OVERRIDES */

    /// @notice Returns the name of the position
    function name() public pure override returns (string memory) {
        return ERC721_NAME;
    }

    /// @notice Returns the symbol of the position
    function symbol() public pure override returns (string memory) {
        return ERC721_SYMBOL;
    }

    /// @notice Returns the token URI of the position
    function tokenURI(uint256 posId) public pure override returns (string memory) {
        return ERC721_URI;
    }

    /* VIEW FUNCTIONS */

    /// @notice Returns the cardinality cap for a perp
    /// @param perpId The ID of the perp to get the cardinality cap for
    /// @return cardinalityCap The cardinality cap for the perp
    function cardinalityCap(PoolId perpId) external view returns (uint16) {
        return states[perpId].twAvg.cardinalityCap;
    }

    /// @notice Returns the time-weighted average sqrt price of a perp, scaled by 2^96
    /// @param perpId The ID of the perp to get the time-weighted average sqrt price of
    /// @param lookbackWindow The lookback window in seconds to calculate the time-weighted average over
    /// @return twAvg The time-weighted average sqrt price
    function timeWeightedAvgSqrtPriceX96(PoolId perpId, uint32 lookbackWindow) external view returns (uint256 twAvg) {
        (uint160 sqrtPrice,,,) = StateLibrary.getSlot0(POOL_MANAGER, perpId);
        return
            TwAvg.timeWeightedAvg(
                states[perpId].twAvg, lookbackWindow, SafeCastLib.toUint32(block.timestamp), sqrtPrice
            );
    }

    /// @notice Returns the funding per position size per second
    /// @param perpId The ID of the perp to get the funding rate for
    /// @return fundingPerSecondX96 The funding per position size per second, scaled by 2^96
    function fundingPerSecondX96(PoolId perpId) external view returns (int256) {
        return states[perpId].funding.fundingPerSecondX96;
    }

    /// @notice Returns the utilization fee per position size per second
    /// @param perpId The ID of the perp to get the utilization fee for
    /// @return utilFeePerSecX96 The utilization fee per position size per second, scaled by 2^96
    function utilFeePerSecX96(PoolId perpId) external view returns (uint256) {
        return states[perpId].utilization.utilFeePerSecX96;
    }

    /// @notice Returns the insurance for a perp
    /// @param perpId The ID of the perp to get the insurance for
    /// @return insurance The insurance for the perp
    function insurance(PoolId perpId) external view returns (uint128) {
        return states[perpId].insurance;
    }

    /// @notice Returns the long and short open interest for takers in a perp
    /// @param perpId The ID of the perp to get open interest for
    /// @return longOI The long open interest
    /// @return shortOI The short open interest
    function takerOpenInterest(PoolId perpId) external view returns (uint128 longOI, uint128 shortOI) {
        return (states[perpId].longOI, states[perpId].shortOI);
    }

    /// @notice Quotes the opening of a maker position without changing state
    /// @param perpId The ID of the perp to simulate opening the position in
    /// @param params The parameters for opening the position
    /// @return unexpectedReason The revert reason if unexpected (empty if successful)
    /// @return perpDelta The movement of perp contracts if the transaction was successful
    /// @return usdDelta The movement of usd if the transaction was successful
    function quoteOpenMakerPosition(PoolId perpId, OpenMakerPositionParams calldata params)
        external
        returns (bytes memory unexpectedReason, int256 perpDelta, int256 usdDelta)
    {
        try PerpLogic.openPos(cfgs[perpId], states[perpId], protocolFee, nextPosId, abi.encode(params), true, true) {}
        catch (bytes memory reason) {
            (unexpectedReason, perpDelta, usdDelta) = Quoter.parseOpen(reason);
        }
    }

    /// @notice Quotes the opening of a taker position without changing state
    /// @param perpId The ID of the perp to simulate opening the position in
    /// @param params The parameters for opening the position
    /// @return unexpectedReason The revert reason if unexpected (empty if successful)
    /// @return perpDelta The movement of perp contracts if the transaction was successful
    /// @return usdDelta The movement of usd if the transaction was successful
    function quoteOpenTakerPosition(PoolId perpId, OpenTakerPositionParams calldata params)
        external
        returns (bytes memory unexpectedReason, int256 perpDelta, int256 usdDelta)
    {
        try PerpLogic.openPos(cfgs[perpId], states[perpId], protocolFee, nextPosId, abi.encode(params), false, true) {}
        catch (bytes memory reason) {
            (unexpectedReason, perpDelta, usdDelta) = Quoter.parseOpen(reason);
        }
    }

    // TODO: if closing maker, we only quote for maker close but want to quote for resulting taker close as well
    /// @notice Quotes the closing of a position without changing state
    /// @param posId The ID of the position to close
    /// @return unexpectedReason The revert reason if unexpected (empty if successful)
    /// @return pnl The pnl of the position at close
    /// @return funding The funding payment of the position at close
    /// @return netMargin The margin of the position after pnl, funding, and fees
    /// @return wasLiquidated Whether the position was liquidated by the close call
    /// @return notional The notional value of the position at close
    function quoteClosePosition(uint256 posId)
        external
        returns (
            bytes memory unexpectedReason,
            int256 pnl,
            int256 funding,
            int256 netMargin,
            bool wasLiquidated,
            uint256 notional
        )
    {
        // params are minimized / maximized where possible to ensure no reverts
        ClosePositionParams memory params = ClosePositionParams(posId, 0, 0, type(uint128).max);
        PoolId perpId = positions[posId].perpId;
        try PerpLogic.closePosition(cfgs[perpId], states[perpId], positions[posId], ownerOf(posId), params, true) {}
        catch (bytes memory reason) {
            (unexpectedReason, pnl, funding, netMargin, wasLiquidated, notional) = Quoter.parseClose(reason);
        }
    }

    /// @notice Quotes a swap in a perp's Uniswap pool without changing state
    /// @param perpId The ID of the perp to quote the swap in
    /// @param zeroForOne Whether to swap currency0 (perp) for currency1 (usd) or vice versa
    /// @param isExactIn Whether the amount specified is the exact input amount
    /// @param amount The amount to swap (input if isExactIn, output otherwise)
    /// @param sqrtPriceLimitX96 The price limit for the swap (0 for no limit)
    /// @return unexpectedReason The revert reason if unexpected (empty if successful)
    /// @return perpDelta The movement of perp contracts
    /// @return usdDelta The movement of usd
    function quoteSwap(
        PoolId perpId,
        bool zeroForOne,
        bool isExactIn,
        uint256 amount,
        uint160 sqrtPriceLimitX96
    ) external returns (bytes memory unexpectedReason, int256 perpDelta, int256 usdDelta) {
        // Default to max/min price limits if not specified
        if (sqrtPriceLimitX96 == 0) {
            sqrtPriceLimitX96 = zeroForOne ? MIN_SQRT_PRICE_X96 : MAX_SQRT_PRICE_X96;
        }

        Router.SwapConfig memory config = Router.SwapConfig({
            poolKey: cfgs[perpId].key,
            isExactIn: isExactIn,
            zeroForOne: zeroForOne,
            amountSpecified: amount,
            sqrtPriceLimitX96: sqrtPriceLimitX96,
            unspecifiedAmountLimit: 0
        });

        bytes memory unlockData = abi.encode(Router.QUOTE_SWAP, abi.encode(config));
        try POOL_MANAGER.unlock(unlockData) {}
        catch (bytes memory reason) {
            (unexpectedReason, perpDelta, usdDelta) = Quoter.parseSwap(reason);
        }
    }

    /// @notice Quotes two sequential swaps without changing state
    /// @dev The second swap executes at the price after the first swap
    /// @param perpId The ID of the perp to quote the swaps in
    /// @param first The parameters for the first swap (zeroForOne, isExactIn, amount, sqrtPriceLimitX96)
    /// @param second The parameters for the second swap (zeroForOne, isExactIn, amount, sqrtPriceLimitX96)
    /// @return unexpectedReason The revert reason if unexpected (empty if successful)
    /// @return perpDelta1 The movement of perp contracts in the first swap
    /// @return usdDelta1 The movement of usd in the first swap
    /// @return perpDelta2 The movement of perp contracts in the second swap
    /// @return usdDelta2 The movement of usd in the second swap
    function quoteTwoSwaps(
        PoolId perpId,
        Router.SwapConfig memory first,
        Router.SwapConfig memory second
    ) external returns (
        bytes memory unexpectedReason,
        int256 perpDelta1,
        int256 usdDelta1,
        int256 perpDelta2,
        int256 usdDelta2
    ) {
        // Set pool keys
        first.poolKey = cfgs[perpId].key;
        second.poolKey = cfgs[perpId].key;

        // Default to max/min price limits if not specified
        if (first.sqrtPriceLimitX96 == 0) {
            first.sqrtPriceLimitX96 = first.zeroForOne ? MIN_SQRT_PRICE_X96 : MAX_SQRT_PRICE_X96;
        }
        if (second.sqrtPriceLimitX96 == 0) {
            second.sqrtPriceLimitX96 = second.zeroForOne ? MIN_SQRT_PRICE_X96 : MAX_SQRT_PRICE_X96;
        }

        Router.TwoSwapsConfig memory config = Router.TwoSwapsConfig({
            first: first,
            second: second
        });

        bytes memory unlockData = abi.encode(Router.QUOTE_TWO_SWAPS, abi.encode(config));
        try POOL_MANAGER.unlock(unlockData) {}
        catch (bytes memory reason) {
            (unexpectedReason, perpDelta1, usdDelta1, perpDelta2, usdDelta2) = Quoter.parseTwoSwaps(reason);
        }
    }
}
