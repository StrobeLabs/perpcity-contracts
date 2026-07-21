// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {Pricing} from "../../mocks/Pricing.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract FixedFunding is IFunding {
    int88 public immutable fundingRate;

    constructor(int88 _fundingRate) {
        fundingRate = _fundingRate;
    }

    function funding(PricePair memory, PricePair memory, uint256) external view returns (int88) {
        return fundingRate;
    }
}

contract IndexAndEmaFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory spots, PricePair memory emas, uint256) external pure returns (int88) {
        uint256 encoded = uint256(spots.index) / Q96 * 1e12 + uint256(emas.index) / Q96;
        return encoded.toInt256().toInt88();
    }
}

contract MarkFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory, PricePair memory, uint256 markPrice) external pure returns (int88) {
        return (markPrice / Q96).toInt256().toInt88();
    }
}

contract FixedFees is IFees {
    uint64 public immutable longFee;
    uint64 public immutable shortFee;

    constructor(uint64 _longFee, uint64 _shortFee) {
        longFee = _longFee;
        shortFee = _shortFee;
    }

    function fees(uint128, PricePair memory, PricePair memory) external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    function utilFees(uint256, uint256) external view returns (uint64, uint64) {
        return (longFee, shortFee);
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }
}

contract FixedBeacon is IBeacon {
    uint256 internal immutable _index;

    constructor(uint256 index_) {
        _index = index_;
    }

    function index() external view returns (uint256) {
        return _index;
    }

    function twAvg(uint32) external view returns (uint256) {
        return _index;
    }

    function increaseCardinalityCap(uint16) external pure {}
}

contract AdminTest is Base {
    using SafeTransferLib for address;

    Perp public perp;

    uint256 public timelock = 1 days;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setTimelock, timelock));
        skip(timelock);
        perp.setTimelock(timelock);
        vm.stopPrank();
    }

    function test_setName() public {
        string memory newName = "New Perp Name";
        vm.prank(PERP_OWNER);
        perp.setName(newName);
        assertEq(perp.name(), newName);
    }

    function test_setSymbol() public {
        string memory newSymbol = "NEW";
        vm.prank(PERP_OWNER);
        perp.setSymbol(newSymbol);
        assertEq(perp.symbol(), newSymbol);
    }

    function test_setTokenURI() public {
        string memory newTokenURI = "new-token-uri";
        vm.prank(PERP_OWNER);
        perp.setTokenURI(newTokenURI);

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 posId = perp.openMaker(maker1Params);
        vm.stopPrank();
        assertEq(perp.tokenURI(posId), newTokenURI);
    }

    function test_setName_Reverts_Unauthorized() public {
        string memory newName = "New Perp Name";
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setName(newName);
    }

    function test_setSymbol_Reverts_Unauthorized() public {
        string memory newSymbol = "NEW";
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setSymbol(newSymbol);
    }

    function test_setTokenURI_Reverts_Unauthorized() public {
        string memory newTokenURI = "new-token-uri";
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setTokenURI(newTokenURI);
    }

    function test_submit() public {
        uint256 newTimelock = timelock + 1 days;
        bytes memory data = abi.encodeCall(Perp.setTimelock, newTimelock);
        vm.prank(PERP_OWNER);
        perp.submit(data);
        assertEq(perp.executableAt(data), block.timestamp + timelock);
    }

    function test_revoke() public {
        uint256 newTimelock = timelock + 1 days;
        bytes memory data = abi.encodeCall(Perp.setTimelock, newTimelock);

        vm.startPrank(PERP_OWNER);
        perp.submit(data);
        perp.revoke(data);
        vm.stopPrank();

        assertEq(perp.executableAt(data), 0);
    }

    function test_submit_Reverts_Unauthorized() public {
        uint256 newTimelock = timelock + 1 days;
        bytes memory data = abi.encodeCall(Perp.setTimelock, newTimelock);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.submit(data);
    }

    function test_submit_Reverts_DataAlreadyPending() public {
        uint256 newTimelock = timelock + 1 days;
        bytes memory data = abi.encodeCall(Perp.setTimelock, newTimelock);

        vm.startPrank(PERP_OWNER);
        perp.submit(data);
        vm.expectRevert(DataAlreadyPending.selector);
        perp.submit(data);
    }

    function test_revoke_Reverts_Unauthorized() public {
        uint256 newTimelock = timelock + 1 days;
        bytes memory data = abi.encodeCall(Perp.setTimelock, newTimelock);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.revoke(data);
    }

    function test_revoke_Reverts_DataNotTimelocked() public {
        uint256 newTimelock = timelock + 1 days;
        bytes memory data = abi.encodeCall(Perp.setTimelock, newTimelock);
        vm.expectRevert(DataNotTimelocked.selector);
        vm.prank(PERP_OWNER);
        perp.revoke(data);
    }

    function test_setBeacon() public {
        IBeacon newBeacon = new FixedBeacon(60 * Q96);
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        perp.setBeacon(newBeacon);
        (IBeacon beacon,,,,,) = perp.modules();
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setBeacon_RefreshesRatesWithNewBeaconIndexAndBoundaryEma() public {
        IFunding funding = new IndexAndEmaFunding();
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFundingModule, funding));
        skip(timelock);
        perp.setFundingModule(funding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        Rates memory rates = perp.rates();
        assertEq(rates.fundingPerDay, int88(75 * 1e12 + 50));
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setBeacon_ForwardsCurrentMarkToFundingModule() public {
        IFunding funding = new MarkFunding();
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFundingModule, funding));
        skip(timelock);
        perp.setFundingModule(funding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        // The pricing module averages the $50 AMM with the $75 premium-adjusted index, producing a $62.50 mark.
        // MarkFunding floors that Q96 price to whole dollars so it fits in the int88 funding-rate return type.
        assertEq(perp.rates().fundingPerDay, int88(62));
    }

    function test_setBeacon_ClampsObservationAboveSupportedDomain() public {
        IBeacon newBeacon = new FixedBeacon(type(uint256).max);
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        (,, uint256 ammPrice,) = perp.poolState();
        uint256 expectedMark = PRICING.fairPrice(ammPrice, MAX_PRICE_X96, INITIAL_INDEX, INITIAL_INDEX);
        assertApproxEqAbs(perp.rates().lastMark, expectedMark, 10);
    }

    function test_setBeacon_ClampsObservationBelowSupportedDomain() public {
        IBeacon newBeacon = new FixedBeacon(0);
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        (,, uint256 ammPrice,) = perp.poolState();
        uint256 expectedMark = PRICING.fairPrice(ammPrice, MIN_PRICE_X96, INITIAL_INDEX, INITIAL_INDEX);
        assertApproxEqAbs(perp.rates().lastMark, expectedMark, 10);
    }

    /// @dev Characterizes the intended beacon-migration semantics: the index EMA deliberately
    /// carries the old beacon's history at the switch and converges to the new beacon's index
    /// over EMA_WINDOW, so EMA-derived pricing/funding transition smoothly rather than jumping.
    /// The IndexAndEmaFunding module encodes (spot index, index EMA) in whole dollars as
    /// spot * 1e12 + ema, so the stored funding rate exposes the EMA trajectory.
    function test_setBeacon_IndexEmaConvergesToNewBeaconOverWindow() public {
        IFunding funding = new IndexAndEmaFunding();
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFundingModule, funding));
        skip(timelock);
        perp.setFundingModule(funding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        // at the switch: new spot, EMA still entirely old-beacon history
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 50));

        // one EMA window later the gap has closed by 1 - 1/e: 50 + 25 * 0.632... = 65.8
        skip(EMA_WINDOW);
        perp.touch();
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 65));

        // many windows later the EMA has fully converged to the new beacon's index
        skip(100 * uint256(EMA_WINDOW));
        perp.touch();
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 75));
    }

    function test_setPricingModule() public {
        IPricing newPricing = new Pricing();
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setPricingModule, newPricing));
        skip(timelock);
        perp.setPricingModule(newPricing);
        (,,,,, IPricing pricing) = perp.modules();
        assertEq(address(pricing), address(newPricing));
    }

    function test_setFundingModule() public {
        int88 newFundingRate = 0.02e18;
        IFunding newFunding = new FixedFunding(newFundingRate);
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFundingModule, newFunding));
        skip(timelock);
        perp.setFundingModule(newFunding);
        (,, IFunding funding,,,) = perp.modules();
        Rates memory rates = perp.rates();
        assertEq(address(funding), address(newFunding));
        assertEq(rates.fundingPerDay, newFundingRate);
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setFeesModule() public {
        uint64 newLongFee = 0.03e18;
        uint64 newShortFee = 0.04e18;
        IFees newFees = new FixedFees(newLongFee, newShortFee);
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFeesModule, newFees));
        skip(timelock);
        perp.setFeesModule(newFees);
        (, IFees fees,,,,) = perp.modules();
        Rates memory rates = perp.rates();
        assertEq(address(fees), address(newFees));
        assertEq(rates.longUtilFeePerDay, newLongFee);
        assertEq(rates.shortUtilFeePerDay, newShortFee);
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setMarginRatiosModule() public {
        IMarginRatios newMarginRatios = IMarginRatios(makeAddr("newMarginRatios"));
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setMarginRatiosModule, newMarginRatios));
        skip(timelock);
        perp.setMarginRatiosModule(newMarginRatios);
        (,,, IMarginRatios marginRatios,,) = perp.modules();
        assertEq(address(marginRatios), address(newMarginRatios));
    }

    function test_setPriceImpactModule() public {
        IPriceImpact newPriceImpact = IPriceImpact(makeAddr("newPriceImpact"));
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setPriceImpactModule, newPriceImpact));
        skip(timelock);
        perp.setPriceImpactModule(newPriceImpact);
        (,,,, IPriceImpact priceImpact,) = perp.modules();
        assertEq(address(priceImpact), address(newPriceImpact));
    }

    function test_setTimelock() public {
        uint256 newTimelock = timelock + 1 days;
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setTimelock, newTimelock));
        skip(timelock);
        perp.setTimelock(newTimelock);
        assertEq(perp.timelock(), newTimelock);
    }

    function test_abdicate() public {
        bytes4 selector = perp.setTimelock.selector;
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.abdicate, selector));
        skip(timelock);
        perp.abdicate(selector);
        assertEq(perp.abdicated(selector), true);
    }

    function test_setBeacon_Reverts_DataNotTimelocked() public {
        IBeacon newBeacon = IBeacon(makeAddr("newBeacon"));
        vm.expectRevert(DataNotTimelocked.selector);
        perp.setBeacon(newBeacon);
    }

    function test_setBeacon_Reverts_TimelockNotExpired() public {
        IBeacon newBeacon = IBeacon(makeAddr("newBeacon"));
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        vm.expectRevert(TimelockNotExpired.selector);
        perp.setBeacon(newBeacon);
    }

    function test_setBeacon_Reverts_Abdicated() public {
        bytes4 selector = perp.setBeacon.selector;
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.abdicate, selector));
        skip(timelock);
        perp.abdicate(selector);
        IBeacon newBeacon = IBeacon(makeAddr("newBeacon"));
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        vm.expectRevert(Abdicated.selector);
        perp.setBeacon(newBeacon);
        vm.stopPrank();
    }
}
