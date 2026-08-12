// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";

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

        // tokenURI now requires an existing tokenId, so mint a position before reading it.
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 posId = perp.openMaker(maker1Params);
        vm.stopPrank();
        assertEq(perp.tokenURI(posId), newTokenURI);
    }

    /// rd3-L-01 — tokenURI reverts for never-minted / burned tokenIds instead of returning the collection URI, so
    /// tokenURI success is a valid ERC-721 existence signal. Baseline returns the URI for any id.
    function test_tokenURI_Reverts_Nonexistent() public {
        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        perp.tokenURI(999);
    }

    function test_setName_boundsLength() public {
        bytes memory tooLong = new bytes(MAX_METADATA_BYTES + 1);
        vm.prank(PERP_OWNER);
        vm.expectRevert(MetadataTooLong.selector);
        perp.setName(string(tooLong));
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
        IBeacon newBeacon = IBeacon(makeAddr("newBeacon"));
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setBeacon, newBeacon));
        skip(timelock);
        perp.setBeacon(newBeacon);
        (IBeacon beacon,,,,,) = perp.modules();
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setPricingModule() public {
        IPricing newPricing = IPricing(makeAddr("newPricing"));
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setPricingModule, newPricing));
        skip(timelock);
        perp.setPricingModule(newPricing);
        (,,,,, IPricing pricing) = perp.modules();
        assertEq(address(pricing), address(newPricing));
    }

    function test_setFundingModule() public {
        IFunding newFunding = IFunding(makeAddr("newFunding"));
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFundingModule, newFunding));
        skip(timelock);
        perp.setFundingModule(newFunding);
        (,, IFunding funding,,,) = perp.modules();
        assertEq(address(funding), address(newFunding));
    }

    function test_setFeesModule() public {
        IFees newFees = IFees(makeAddr("newFees"));
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFeesModule, newFees));
        skip(timelock);
        perp.setFeesModule(newFees);
        (, IFees fees,,,,) = perp.modules();
        assertEq(address(fees), address(newFees));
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
