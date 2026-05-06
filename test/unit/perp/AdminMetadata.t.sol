// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import {Perp} from "../../src/Perp.sol";
// import {Ownable} from "@solady/src/auth/Ownable.sol";

// contract AdminMetadataTest is Base {
//     function test_setName_updatesName() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         string memory newName = "New Perp Name";

//         vm.prank(FEE_RECIPIENT);
//         perp.setName(newName);

//         assertEq(perp.name(), "New Perp Name");
//     }

//     function test_setSymbol_updatesSymbol() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         string memory newSymbol = "NEW";

//         vm.prank(FEE_RECIPIENT);
//         perp.setSymbol(newSymbol);

//         assertEq(perp.symbol(), "NEW");
//     }

//     function test_setTokenURI_updatesTokenURI() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         string memory newTokenUri = "new-uri";

//         vm.prank(FEE_RECIPIENT);
//         perp.setTokenURI(newTokenUri);

//         assertEq(perp.tokenURI(1), "new-uri");
//     }

//     function test_metadataSetters_revertForNonOwner() public {
//         (, Perp perp,) = deployBeaconAndPerp();

//         vm.expectRevert(Ownable.Unauthorized.selector);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.setName("Bad");

//         vm.expectRevert(Ownable.Unauthorized.selector);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.setSymbol("BAD");

//         vm.expectRevert(Ownable.Unauthorized.selector);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.setTokenURI("bad-uri");
//     }
// }
