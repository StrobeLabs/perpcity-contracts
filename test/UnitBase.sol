// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../src/Perp.sol";
import "../src/libraries/Constants.sol";
import {Test} from "forge-std/Test.sol";
import "../src/libraries/SharedStructs.sol";
import {Fees} from "../src/modules/Fees.sol";
import {Funding} from "../src/modules/Funding.sol";
import {PerpFactory} from "../src/PerpFactory.sol";
import {Pricing} from "../src/modules/Pricing.sol";
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {ModuleRegistry} from "../src/ModuleRegistry.sol";
import {AccountingToken} from "../src/AccountingToken.sol";
import {Modules} from "../src/libraries/SharedStructs.sol";
import {PriceImpact} from "../src/modules/PriceImpact.sol";
import {MarginRatios} from "../src/modules/MarginRatios.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {ProtocolFeeManager} from "../src/ProtocolFeeManager.sol";
import {BeaconRegistry} from "@strobe/beacons/src/BeaconRegistry.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE} from "./utils/PoolManagerBytecode.sol";

abstract contract Base is Test {
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    struct FeeAmts {
        uint256 creatorFee;
        uint256 insuranceFee;
        uint256 lpFee;
        uint256 protocolFee;
        uint128 totalFee;
    }

    // maximum protocol fee passed into ProtocolFeeManager constructor (0.1%)
    uint256 public constant MAX_PROTOCOL_FEE = 0.001e6;

    // starting protocol fee (0.01%)
    uint24 public constant PROTOCOL_FEE = 0.0001e6;
    address public constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000000aa0);

    // initial index parameter for an identity beacon implementation (50 scaled by 2^96)
    uint256 public constant INITIAL_INDEX = 50 * Q96;

    // perp parameters
    string public constant PERP_NAME = "Test Perp";
    string public constant PERP_SYMBOL = "TEST";
    string public constant PERP_TOKEN_URI = "test-uri";
    uint24 public constant EMA_WINDOW = 10 minutes;
    bytes32 public constant PERP_SALT = bytes32("salt");

    // maker position 1 parameters
    uint128 public constant MAKER_1_MARGIN = 100e6; // 100 USDC
    int24 public constant MAKER_1_TICK_LOWER = 38700; // ~ $47.93
    int24 public constant MAKER_1_TICK_UPPER = 39540; // ~ $52.13
    uint128 public constant MAKER_1_LIQUIDITY = 335000000;

    // maker position 2 parameters
    uint128 public constant MAKER_2_MARGIN = 100e6; // 100 USDC
    int24 public constant MAKER_2_TICK_LOWER = 36870; // ~ $39.92
    int24 public constant MAKER_2_TICK_UPPER = 40950; // ~ $60.03
    uint128 public constant MAKER_2_LIQUIDITY = 70000000;

    // taker position 1 parameters
    uint128 public constant TAKER_1_MARGIN = 10e6; // 10 USDC
    int256 public constant TAKER_1_PERP_DELTA = 0.4e6; // 0.4 perps (long)

    // taker position 2 parameters
    uint128 public constant TAKER_2_MARGIN = 10e6; // 10 USDC
    int256 public constant TAKER_2_PERP_DELTA = -0.4e6; // -0.4 perps (short)

    // backstop margin
    uint128 public constant BACKSTOP_MARGIN = 100e6; // 100 USDC

    // donation amount
    uint128 public constant DONATION_AMOUNT = 100e6; // 100 USDC

    // reusuable position parameters
    uint256 public constant MAX_AMT0_IN = type(uint256).max;
    uint256 public constant MAX_AMT1_IN = type(uint256).max;
    uint256 public constant MIN_AMT0_OUT = 0;
    uint256 public constant MIN_AMT1_OUT = 0;

    // participants
    address public CORE_OWNER = makeAddr("CORE_OWNER");
    address public immutable PERP_OWNER = makeAddr("PERP_OWNER");
    address public immutable MAKER_1_OPENER = makeAddr("MAKER_1_OPENER");
    address public immutable MAKER_1_HOLDER = makeAddr("MAKER_1_HOLDER");
    address public immutable MAKER_2_OPENER = makeAddr("MAKER_2_OPENER");
    address public immutable MAKER_2_HOLDER = makeAddr("MAKER_2_HOLDER");
    address public immutable TAKER_1_OPENER = makeAddr("TAKER_1_OPENER");
    address public immutable TAKER_1_HOLDER = makeAddr("TAKER_1_HOLDER");
    address public immutable TAKER_2_OPENER = makeAddr("TAKER_2_OPENER");
    address public immutable TAKER_2_HOLDER = makeAddr("TAKER_2_HOLDER");
    address public immutable LIQUIDATOR = makeAddr("LIQUIDATOR");
    address public immutable LIQUIDATION_FEE_RECIPIENT = makeAddr("LIQUIDATION_FEE_RECIPIENT");
    address public immutable BACKSTOP_RECIPIENT = makeAddr("BACKSTOP_RECIPIENT");
    address public immutable FEE_RECIPIENT = makeAddr("FEE_RECIPIENT");
    address public immutable DONOR = makeAddr("DONOR");

    // core contracts
    BeaconRegistry public immutable BEACON_REGISTRY = new BeaconRegistry(CORE_OWNER);
    ModuleRegistry public immutable MODULE_REGISTRY = new ModuleRegistry(CORE_OWNER);
    AccountingToken public immutable ACCOUNTING_TOKEN_IMPL = new AccountingToken();
    ProtocolFeeManager public immutable PROTOCOL_FEE_MANAGER = new ProtocolFeeManager(CORE_OWNER, MAX_PROTOCOL_FEE);
    PerpFactory public PERP_FACTORY;

    // module contract implementations
    Pricing public immutable PRICING = new Pricing();
    Funding public immutable FUNDING = new Funding();
    Fees public immutable FEES = new Fees();
    MarginRatios public immutable MARGIN_RATIOS = new MarginRatios();
    PriceImpact public immutable PRICE_IMPACT = new PriceImpact();

    // beacon and related
    ECDSAVerifier public ecdsaVerifier;
    IdentityBeacon public identityBeacon;
    address public beaconSigner;
    uint256 public beaconSignerPk;
    uint256 public beaconNonce = 1;

    // modules in struct form used for perp creation parameters
    Modules public modules = Modules({
        beacon: IBeacon(address(0)), // set in setUp
        fees: FEES,
        funding: FUNDING,
        marginRatios: MARGIN_RATIOS,
        priceImpact: PRICE_IMPACT,
        pricing: PRICING
    });

    // maker 1 params in struct form
    OpenMakerParams public maker1Params = OpenMakerParams({
        holder: MAKER_1_HOLDER,
        margin: MAKER_1_MARGIN,
        tickLower: MAKER_1_TICK_LOWER,
        tickUpper: MAKER_1_TICK_UPPER,
        liquidity: MAKER_1_LIQUIDITY,
        maxAmt0In: MAX_AMT0_IN,
        maxAmt1In: MAX_AMT1_IN
    });

    // maker 2 params in struct form
    OpenMakerParams public maker2Params = OpenMakerParams({
        holder: MAKER_2_HOLDER,
        margin: MAKER_2_MARGIN,
        tickLower: MAKER_2_TICK_LOWER,
        tickUpper: MAKER_2_TICK_UPPER,
        liquidity: MAKER_2_LIQUIDITY,
        maxAmt0In: MAX_AMT0_IN,
        maxAmt1In: MAX_AMT1_IN
    });

    // taker 1 params in struct form
    OpenTakerParams public taker1Params = OpenTakerParams({
        holder: TAKER_1_HOLDER, margin: TAKER_1_MARGIN, perpDelta: TAKER_1_PERP_DELTA, amt1Limit: MAX_AMT1_IN
    });

    // taker 2 params in struct form
    OpenTakerParams public taker2Params = OpenTakerParams({
        holder: TAKER_2_HOLDER, margin: TAKER_2_MARGIN, perpDelta: TAKER_2_PERP_DELTA, amt1Limit: MIN_AMT1_OUT
    });

    function setUp() public virtual {
        // deploy pool manager to POOL_MANAGER
        vm.etch(address(POOL_MANAGER), ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE);

        // deploy testnet usdc to USDC
        deployCodeTo("TestnetUSDC.sol", abi.encode(CORE_OWNER), USDC);

        PERP_FACTORY =
            new PerpFactory(address(ACCOUNTING_TOKEN_IMPL), PROTOCOL_FEE_MANAGER, IHooks(TEST_PERP_GUARD_HOOK));
        deployCodeTo("PerpGuardHook.sol", abi.encode(address(PERP_FACTORY)), TEST_PERP_GUARD_HOOK);

        // set protocol fee
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(PROTOCOL_FEE);

        // deploy beacon
        (beaconSigner, beaconSignerPk) = makeAddrAndKey("beaconSigner");
        ecdsaVerifier = new ECDSAVerifier(beaconSigner);
        identityBeacon = new IdentityBeacon(ecdsaVerifier, INITIAL_INDEX);
        modules.beacon = identityBeacon;
    }

    function updateBeacon(uint256 index) public {
        uint256[] memory measurement = new uint256[](1);
        measurement[0] = index;

        uint256 nonce = beaconNonce++;
        bytes memory inputs = abi.encode(measurement, nonce);

        bytes32 digest = ecdsaVerifier.digest(measurement, nonce);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(beaconSignerPk, digest);

        bytes memory proof = abi.encodePacked(r, s, v);
        identityBeacon.update(proof, inputs);
    }

    function position(Perp perp, uint256 posId) public view returns (Position memory) {
        (
            BalanceDelta delta,
            uint128 margin,
            uint24 liqMarginRatio,
            uint24 backstopMarginRatio,
            int256 lastCumlFundingX96
        ) = perp.positions(posId);
        return Position(delta, margin, liqMarginRatio, backstopMarginRatio, lastCumlFundingX96);
    }

    function makerDetails(Perp perp, uint256 posId) public view returns (Maker memory) {
        (
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 lastLongUtilEarningsX96,
            uint256 lastShortUtilEarningsX96,
            Capacity memory capacity,
            MakerFunding memory lastCumlFunding
        ) = perp.makerDetails(posId);
        return Maker(
            tickLower,
            tickUpper,
            liquidity,
            lastLongUtilEarningsX96,
            lastShortUtilEarningsX96,
            capacity,
            lastCumlFunding
        );
    }

    function takerDetails(Perp perp, uint256 posId) public view returns (Taker memory) {
        (uint256 lastLongUtilPaymentsX96, uint256 lastShortUtilPaymentsX96) = perp.takerDetails(posId);
        return Taker(lastLongUtilPaymentsX96, lastShortUtilPaymentsX96);
    }

    function cumulatives(Perp perp) public view returns (Cumulatives memory) {
        (
            int256 fundingX96,
            int256 fundingDivSqrtPX96,
            uint256 longUtilPaymentsX96,
            uint256 shortUtilPaymentsX96,
            uint256 longUtilEarningsX96,
            uint256 shortUtilEarningsX96
        ) = perp.cumulatives();
        return Cumulatives({
            fundingX96: fundingX96,
            fundingDivSqrtPX96: fundingDivSqrtPX96,
            longUtilPaymentsX96: longUtilPaymentsX96,
            shortUtilPaymentsX96: shortUtilPaymentsX96,
            longUtilEarningsX96: longUtilEarningsX96,
            shortUtilEarningsX96: shortUtilEarningsX96
        });
    }

    function feeAmts(Position memory pos, uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
        public
        pure
        returns (FeeAmts memory)
    {
        uint256 volume = pos.delta.amount1().abs();

        uint256 creatorFeeAmt = volume.fullMulDivUp(creatorFee, E6);
        uint256 insuranceFeeAmt = volume.fullMulDivUp(insuranceFee, E6);
        uint256 lpFeeAmt = volume.fullMulDivUp(lpFee, E6);
        uint256 protocolFeeAmt = volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint128 totalFeeAmt = (creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt).toUint128();

        return FeeAmts({
            creatorFee: creatorFeeAmt,
            insuranceFee: insuranceFeeAmt,
            lpFee: lpFeeAmt,
            protocolFee: protocolFeeAmt,
            totalFee: totalFeeAmt
        });
    }
}
