// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {PerpFactory} from "../src/PerpFactory.sol";
import "../src/libraries/Structs.sol";

/// @notice Deploys an initialized market proxy, accounting tokens, and V4 pool atomically through the factory.
/// @dev Deploy the protocol with Deploy.s.sol first. Configure PERP_FACTORY, OWNER, PERP_NAME, PERP_SYMBOL,
/// PERP_TOKEN_URI, BEACON, FEES_MODULE, FUNDING_MODULE, MARGIN_RATIOS_MODULE, PRICE_IMPACT_MODULE,
/// PRICING_MODULE, EMA_WINDOW, and PERP_SALT. Run `forge script script/DeployPerpProxy.s.sol --rpc-url <chain>`;
/// add --broadcast --verify after simulation. The factory supplies the locked Perp implementation.
contract DeployPerpProxy is Script {
    /// @notice Creates a complete market using the configured factory and market parameters.
    /// @return proxy The initialized market proxy.
    /// @return implementation The implementation currently selected by the factory for new markets.
    function run() public returns (address proxy, address implementation) {
        PerpFactory factory = PerpFactory(vm.envAddress("PERP_FACTORY"));
        Modules memory modules = Modules({
            beacon: IBeacon(vm.envAddress("BEACON")),
            fees: IFees(vm.envAddress("FEES_MODULE")),
            funding: IFunding(vm.envAddress("FUNDING_MODULE")),
            marginRatios: IMarginRatios(vm.envAddress("MARGIN_RATIOS_MODULE")),
            priceImpact: IPriceImpact(vm.envAddress("PRICE_IMPACT_MODULE")),
            pricing: IPricing(vm.envAddress("PRICING_MODULE"))
        });
        uint256 emaWindow = vm.envUint("EMA_WINDOW");
        require(emaWindow <= type(uint24).max, "EMA_WINDOW exceeds uint24");
        address owner = vm.envAddress("OWNER");
        string memory name = vm.envString("PERP_NAME");
        string memory symbol = vm.envString("PERP_SYMBOL");
        string memory tokenUri = vm.envString("PERP_TOKEN_URI");
        bytes32 salt = vm.envBytes32("PERP_SALT");
        implementation = factory.PERP_IMPLEMENTATION();

        vm.startBroadcast();
        proxy = factory.createPerp(owner, name, symbol, tokenUri, modules, uint24(emaWindow), salt);
        vm.stopBroadcast();
    }
}
