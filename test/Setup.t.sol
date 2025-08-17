// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IUniversalRouter} from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPerpManager} from "../src/interfaces/IPerpManager.sol";

contract Setup is Test {
    IPoolManager public poolManager;
    IPositionManager public positionManager;
    IUniversalRouter public universalRouter;
    address public usdc;

    uint128 public constant PERP_CREATION_FEE = 5e5; // 5 USDC
    address public immutable PERP_CREATION_FEE_RECIPIENT = makeAddr("perp creation fee recipient");

    function setUp() public {
        // addresses on base mainnet (https://docs.uniswap.org/contracts/v4/deployments#base-8453)
        poolManager = IPoolManager(0x498581fF718922c3f8e6A244956aF099B2652b2b);
        positionManager = IPositionManager(0x7C5f5A4bBd8fD63184577525326123B519429bDc);
        universalRouter = IUniversalRouter(0x6fF5693b99212Da76ad316178A184AB56D299b43);

        // addresses on base mainnet (https://developers.circle.com/stablecoins/usdc-contract-addresses)
        usdc = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

        // Since PerpManager.sol is a hook, we need to deploy it to an address with the correct flags
        address flags = address(
            uint160(
                Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                    | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.BEFORE_DONATE_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            ) ^ (0x5555 << 144) // Namespace the address to avoid collisions
        );

        // Add all necessary constructor arguments for PerpManager.sol
        bytes memory constructorArgs = abi.encode(IPerpManager.ExternalContracts({
            poolManager: poolManager,
            posm: positionManager,
            router: universalRouter,
            usdc: usdc
        }), PERP_CREATION_FEE, PERP_CREATION_FEE_RECIPIENT);

        // Use StdCheats.deployCodeTo to deploy the PerpManager.sol contract to the flags address
        deployCodeTo("PerpManager.sol:PerpManager", constructorArgs, flags);
    }
}