// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE} from "../utils/PoolManagerBytecode.sol";
import {PerpManager} from "../../src/PerpManager.sol";
import {BeaconRegistry} from "../../src/beacons/BeaconRegistry.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {OwnableBeacon} from "../../src/beacons/ownable/OwnableBeacon.sol";
import {Fees} from "../../src/modules/Fees.sol";
import {MarginRatios} from "../../src/modules/MarginRatios.sol";
import {Lockup} from "../../src/modules/Lockup.sol";
import {SqrtPriceImpactLimit} from "../../src/modules/SqrtPriceImpactLimit.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {TestnetUSDC} from "../utils/TestnetUSDC.sol";

abstract contract PerpManagerTestBase is Test {
    IPoolManager public poolManager = IPoolManager(BASE_SEPOLIA_POOL_MANAGER);
    ERC20 public usdc = ERC20(USDC);

    BeaconRegistry public beaconRegistry;
    PerpManager public perpManager;

    Fees public fees;
    MarginRatios public marginRatios;
    Lockup public lockup;
    SqrtPriceImpactLimit public sqrtPriceImpactLimit;

    address public owner = makeAddr("owner");

    /* SETUP */

    function setUp() public {
        // deploy pool manager
        vm.etch(BASE_SEPOLIA_POOL_MANAGER, BASE_SEPOLIA_POOL_MANAGER_BYTECODE);

        // deploy usdc
        deployCodeTo("TestnetUSDC.sol", USDC);

        // deploy beacon registry
        beaconRegistry = new BeaconRegistry(owner);

        // deploy perp manager
        perpManager = new PerpManager(owner, beaconRegistry);

        // deploy modules
        fees = new Fees(address(perpManager));
        marginRatios = new MarginRatios();
        lockup = new Lockup();
        sqrtPriceImpactLimit = new SqrtPriceImpactLimit();
    }

    /* DEPLOYERS */

    function deployBeacon(uint256 initialIndexX96, uint16 initialCardinalityCap) internal returns (OwnableBeacon beacon) {
        beacon = new OwnableBeacon(owner, initialIndexX96, initialCardinalityCap);
    }

    /* UTILITY */

    /// @dev via ir sometimes caches the block.timestamp
    ///      call this.time() to get an up to date value
    function time() external view returns (uint256) {
        return block.timestamp;
    }

    // function x96toE6(uint256 x96) internal pure returns (uint256) {
    //     return FixedPointMathLib.fullMulDiv(x96, SCALE_1E6, UINT_Q96);
    // }

    // function x96toE6(int256 x96) internal pure returns (int256) {
    //     return SignedMath.fullMulDivSigned(x96, SCALE_1E6.toInt256(), UINT_Q96);
    // }

    // function sqrtPriceX96ToPriceX96(uint160 sqrtPriceX96) internal pure returns (uint256) {
    //     return FixedPointMathLib.fullMulDiv(sqrtPriceX96, sqrtPriceX96, UINT_Q96);
    // }

    // function cfg(PoolId perpId) internal view returns (IPerpManager.PerpConfig memory perpConfig) {
    //     (
    //         perpConfig.key,
    //         perpConfig.creator,
    //         perpConfig.vault,
    //         perpConfig.beacon,
    //         perpConfig.fees,
    //         perpConfig.marginRatios,
    //         perpConfig.lockupPeriod,
    //         perpConfig.sqrtPriceImpactLimit
    //     ) = perpManager.cfgs(perpId);
    // }

    // function pos(uint256 posId) internal view returns (IPerpManager.Position memory position) {
    //     (
    //         position.perpId,
    //         position.margin,
    //         position.entryPerpDelta,
    //         position.entryUsdDelta,
    //         position.entryCumlFundingX96,
    //         position.entryCumlBadDebtX96,
    //         position.entryCumlUtilizationX96,
    //         position.marginRatios,
    //         position.makerDetails
    //     ) = perpManager.positions(posId);
    // }
}