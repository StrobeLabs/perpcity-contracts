// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { UniversalRouter } from "@uniswap/universal-router/contracts/UniversalRouter.sol";
import { Commands } from "@uniswap/universal-router/contracts/libraries/Commands.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { AccountingToken } from "./AccountingToken.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";

// TODO: add max / min size / margin
// TODO: set uniswap lp fee to 0
// TODO: require first lp to set price to 1, maybe done in factory when perp is deployed
// TODO: make globals immutable if not upgradeable
// TODO: maybe use Permit2 for approvals
// TODO: edit PoolKey in constructor
// TODO: decided between global approval since accounting tokens or per swap approval
// TODO: proper globals ordering
// TODO: correct lp accounting
// TODO: add funding for takers
// TODO: add funding for makers
// TODO: add liquidations for takers
// TODO: add liquidations for makers (not sure if different)
// less arbitrary strting accounting token supplies (if it even matters) (no overflow but enough to cover trades)

contract PerpHook is BaseHook {
    struct Position {
        bool isLong;
        uint256 size;
        uint256 margin;
        uint256 entryValue;
        int256 entryCumulativeFunding;
    }

    UniversalRouter public router;
    PoolKey public key;
    mapping(address holder => Position position) public positions;
    IERC20 public vPERP;
    IERC20 public vUSD;
    uint256 public priceMultiplier = 50e6;
    int256 public cumulativeFunding;
    uint256 public constant MAX_LEVERAGE = 10;

    error PositionAlreadyExists();
    error InsufficientMargin();
    
    constructor(address payable _router, IPoolManager _poolManager) BaseHook(_poolManager) {
        router = UniversalRouter(_router);
        vPERP = new AccountingToken("vPERP", "vPERP", 1000000e18);
        vUSD = new AccountingToken("vUSD", "vUSD", 1000000e18);

        key = PoolKey({
            currency0: Currency.wrap(address(vPERP)),
            currency1: Currency.wrap(address(vUSD)),
            fee: 0,
            tickSpacing: 100,
            hooks: IHooks(this)
        });
    }

    function getHookPermissions() public pure virtual override returns (Hooks.Permissions memory permissions) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function openPosition(bool isLong, uint256 size, uint256 margin) external {
        if (positions[msg.sender].size > 0) revert PositionAlreadyExists();
        
        uint256 entryValue;
        
        if (isLong) {
            // For long positions: exact output swap to get the exact size of vPERP
            // zeroForOne = false because we're swapping vUSD (currency1) for vPERP (currency0)
            uint256 amountIn = _swapExactOutputSingle(
                uint128(size),           // Exact amount of vPERP to receive
                uint128(type(uint128).max), // Maximum amount of vUSD to spend
                false                    // Swap from vUSD to vPERP (currency1 to currency0)
            );
            
            // Calculate the position's entry value with price multiplier
            entryValue = amountIn * priceMultiplier;
            
            // Check if margin is sufficient based on leverage
            if (entryValue > margin * MAX_LEVERAGE) revert InsufficientMargin();
        } else {
            // For short positions: exact input swap to sell the exact size of vPERP
            // zeroForOne = true because we're swapping vPERP (currency0) for vUSD (currency1)
            uint256 amountOut = _swapExactInputSingle(
                uint128(size),           // Exact amount of vPERP to sell
                0,                       // Accept any amount of vUSD
                true                     // Swap from vPERP to vUSD (currency0 to currency1)
            );
            
            // Calculate the position's entry value with price multiplier
            entryValue = amountOut * priceMultiplier;
            
            // Check if margin is sufficient based on leverage
            if (entryValue > margin * MAX_LEVERAGE) revert InsufficientMargin();
        }
        
        // TODO: Update cumulative funding rate
        // _updateCumulativeFunding();
        
        // Store the position
        positions[msg.sender] = Position({
            isLong: isLong,
            size: size,
            margin: margin,
            entryValue: entryValue,
            entryCumulativeFunding: cumulativeFunding
        });
        
        // Transfer margin from user to contract
        vUSD.transferFrom(msg.sender, address(this), margin);
    }

    function _swapExactInputSingle(
        uint128 amountIn,      // Exact amount of tokens to swap
        uint128 minAmountOut,  // Minimum amount of output tokens expected
        bool zeroForOne        // Direction of the swap (true = token0 to token1, false = token1 to token0)
    ) internal returns (uint256 amountOut) {
        // Encode the Universal Router command
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);

        // Encode V4Router actions
        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN_SINGLE),
            uint8(Actions.SETTLE_ALL),
            uint8(Actions.TAKE_ALL)
        );

        // Prepare parameters for each action
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minAmountOut,
                hookData: bytes("")
            })
        );
        
        // Set input and output currencies based on swap direction
        params[1] = abi.encode(zeroForOne ? key.currency0 : key.currency1, amountIn);
        params[2] = abi.encode(zeroForOne ? key.currency1 : key.currency0, minAmountOut);

        // Combine actions and params into inputs
        inputs[0] = abi.encode(actions, params);

        // Execute the swap
        uint256 deadline = block.timestamp + 20;
        router.execute(commands, inputs, deadline);

        // Verify and return the output amount
        address outputToken = Currency.unwrap(zeroForOne ? key.currency1 : key.currency0);
        amountOut = IERC20(outputToken).balanceOf(address(this));
        require(amountOut >= minAmountOut, "Insufficient output amount");
        return amountOut;
    }

    function _swapExactOutputSingle(
        uint128 amountOut,     // Exact amount of output tokens desired
        uint128 maxAmountIn,   // Maximum amount of input tokens to spend
        bool zeroForOne        // Direction of the swap (true = token0 to token1, false = token1 to token0)
    ) internal returns (uint256 amountIn) {
        // Encode the Universal Router command
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);

        // Encode V4Router actions
        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_OUT_SINGLE),
            uint8(Actions.SETTLE_ALL),
            uint8(Actions.TAKE_ALL)
        );

        // Prepare parameters for each action
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactOutputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountOut: amountOut,
                amountInMaximum: maxAmountIn,
                hookData: bytes("")
            })
        );
        
        // Set input and output currencies based on swap direction
        params[1] = abi.encode(zeroForOne ? key.currency0 : key.currency1, maxAmountIn);
        params[2] = abi.encode(zeroForOne ? key.currency1 : key.currency0, amountOut);

        // Combine actions and params into inputs
        inputs[0] = abi.encode(actions, params);

        // Execute the swap
        uint256 deadline = block.timestamp + 20;
        router.execute(commands, inputs, deadline);

        // Calculate the actual amount of input tokens used
        address inputToken = Currency.unwrap(zeroForOne ? key.currency0 : key.currency1);
        uint256 remainingInput = IERC20(inputToken).balanceOf(address(this));
        amountIn = maxAmountIn - remainingInput;
        
        // Verify we received the expected output amount
        address outputToken = Currency.unwrap(zeroForOne ? key.currency1 : key.currency0);
        uint256 receivedOutput = IERC20(outputToken).balanceOf(address(this));
        require(receivedOutput >= amountOut, "Insufficient output amount");
        
        return amountIn;
    }

    // function mintLiquidityPosition(
    //     int24 tickLower,
    //     int24 tickUpper,
    //     uint256 liquidity,
    //     uint128 amount0Max,
    //     uint128 amount1Max,
    //     address recipient
    // ) external returns (uint256 tokenId) {
    //     // Import the IPositionManager interface
    //     IPositionManager positionManager = IPositionManager(/* address of position manager */);
        
    //     // Encode the actions for adding liquidity
    //     bytes memory actions = abi.encodePacked(
    //         uint8(Actions.MINT_POSITION), 
    //         uint8(Actions.SETTLE_PAIR)
    //     );
        
    //     // Prepare parameters for each action
    //     bytes[] memory params = new bytes[](2);
        
    //     // Parameters for MINT_POSITION
    //     params[0] = abi.encode(
    //         key,                // PoolKey - use the existing key from the contract
    //         tickLower,          // Lower tick boundary
    //         tickUpper,          // Upper tick boundary
    //         liquidity,          // Amount of liquidity to add
    //         amount0Max,         // Maximum amount of token0 (vPERP)
    //         amount1Max,         // Maximum amount of token1 (vUSD)
    //         recipient,          // Who receives the NFT position
    //         bytes("")           // No hook data needed
    //     );
        
    //     // Parameters for SETTLE_PAIR
    //     params[1] = abi.encode(key.currency0, key.currency1);
        
    //     // Approve tokens for the position manager if needed
    //     vPERP.approve(address(positionManager), amount0Max);
    //     vUSD.approve(address(positionManager), amount1Max);
        
    //     // Set deadline for the transaction
    //     uint256 deadline = block.timestamp + 60;
        
    //     // Calculate value to pass if currency0 is native ETH (which it isn't in this case)
    //     uint256 valueToPass = 0; // Since we're using ERC20 tokens, not ETH
        
    //     // Call modifyLiquidities to add the liquidity
    //     bytes memory result = positionManager.modifyLiquidities{value: valueToPass}(
    //         abi.encode(actions, params),
    //         deadline
    //     );
        
    //     // Decode the result to get the tokenId
    //     tokenId = abi.decode(result, (uint256));
        
    //     // Return the tokenId of the newly created position
    //     return tokenId;
    // }

    // function _burnLiquidityPosition(
    //     uint256 tokenId,
    //     uint128 amount0Min,
    //     uint128 amount1Min
    // ) internal returns (uint128 amount0, uint128 amount1) {
    //     // Get the position manager interface
    //     IPositionManager positionManager = IPositionManager(/* address of position manager */);
        
    //     // Encode the action for burning a position
    //     bytes memory actions = abi.encodePacked(uint8(Actions.BURN_POSITION));
        
    //     // Prepare parameters for the burn action
    //     bytes[] memory params = new bytes[](1);
        
    //     // Parameters for BURN_POSITION
    //     params[0] = abi.encode(
    //         tokenId,            // Position identifier
    //         amount0Min,         // Minimum amount of token0 (vPERP) expected
    //         amount1Min,         // Minimum amount of token1 (vUSD) expected
    //         bytes("")           // No hook data needed
    //     );
        
    //     // Set deadline for the transaction
    //     uint256 deadline = block.timestamp + 60;
        
    //     // Call modifyLiquidities to burn the position
    //     bytes memory result = positionManager.modifyLiquidities(
    //         abi.encode(actions, params),
    //         deadline
    //     );
        
    //     // Decode the result to get the amounts returned
    //     (amount0, amount1) = abi.decode(result, (uint128, uint128));
        
    //     // Return the amounts of tokens received from burning the position
    //     return (amount0, amount1);
    // }
}