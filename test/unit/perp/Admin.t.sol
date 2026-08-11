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
import {Funding} from "../../mocks/Funding.sol";
import {Fees} from "../../mocks/Fees.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";

contract AdminTest is Base {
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
        assertEq(perp.tokenURI(0), newTokenURI);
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

    // Mechanism J note: the module setters now CHECKPOINT (accrue + refresh) before switching, so a
    // switched-in beacon/funding/fees module is actually exercised during the call. These fixtures use
    // functional mock modules instead of dummy EOAs; an EOA would revert inside the checkpoint. This is a
    // fixture correction (the setter now touches the module), not a weakening of any assertion.

    function test_setBeacon() public {
        IBeacon newBeacon = new IdentityBeacon(ecdsaVerifier, INITIAL_INDEX);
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
        IFunding newFunding = new Funding();
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setFundingModule, newFunding));
        skip(timelock);
        perp.setFundingModule(newFunding);
        (,, IFunding funding,,,) = perp.modules();
        assertEq(address(funding), address(newFunding));
    }

    function test_setFeesModule() public {
        IFees newFees = new Fees();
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
