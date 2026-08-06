// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "./Perp.sol";
import "./libraries/Structs.sol";
import {IPerpDeployer} from "./interfaces/IPerpDeployer.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IProtocolFeeManager} from "./interfaces/IProtocolFeeManager.sol";

/// @dev OVERVIEW
/// This contract deploys Perp instances on behalf of the PerpFactory. Splitting deployment out of the factory keeps
/// the Perp creation code out of the factory's runtime bytecode, which would otherwise push the factory over the
/// EIP-170 contract size limit.
///
/// @dev TRUST ASSUMPTIONS
/// deployPerp is permissionless: calling it directly only produces a Perp that no factory registers, which is
/// equivalent to deploying a Perp yourself. The factory's perps mapping remains the source of truth for
/// factory-created markets.

contract PerpDeployer is IPerpDeployer {
    function deployPerp(
        IProtocolFeeManager protocolFeeManager,
        uint256 protocolFee,
        address owner,
        string memory name,
        string memory symbol,
        string memory tokenUri,
        Modules memory modules,
        PoolKey memory poolKey,
        uint24 emaWindow,
        uint128 index
    ) external returns (address perp) {
        perp = address(
            new Perp(protocolFeeManager, protocolFee, owner, name, symbol, tokenUri, modules, poolKey, emaWindow, index)
        );
    }
}
