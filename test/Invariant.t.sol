// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../src/PerpManager.sol";

import {USDC} from "../src/libraries/Constants.sol";
import {PerpHandler} from "./PerpHandler.sol";
import {DeployPoolManager} from "./utils/DeployPoolManager.sol";
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {Test} from "forge-std/Test.sol";

contract InvariantTest is Test, DeployPoolManager {
    function setUp() public {
        // deployPoolManager();
        // deployCodeTo("TestnetUSDC.sol", "", USDC);
        // address owner = makeAddr("owner");

        // PerpManager perpManager = new PerpManager(owner);
        // PerpHandler perpHandler = new PerpHandler(perpManager, USDC, 10);

        // targetContract(address(perpHandler));

        // bytes4[] memory selectors = new bytes4[](7);
        // selectors[0] = PerpHandler.createPerp.selector;
        // selectors[1] = PerpHandler.openMakerPosition.selector;
        // selectors[2] = PerpHandler.addMakerMargin.selector;
        // selectors[3] = PerpHandler.closeMakerPosition.selector;
        // selectors[4] = PerpHandler.openTakerPosition.selector;
        // selectors[5] = PerpHandler.addTakerMargin.selector;
        // selectors[6] = PerpHandler.closeTakerPosition.selector;

        // targetSelector(FuzzSelector({addr: address(perpHandler), selectors: selectors}));
    }

    function invariant_no_reverts() public {
        vm.skip(true); // skip test
    }
}
