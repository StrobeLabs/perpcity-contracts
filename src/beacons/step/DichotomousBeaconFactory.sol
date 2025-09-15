// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {IHalo2Verifier} from "../../interfaces/IHalo2Verifier.sol";
import {IVerifierWrapper} from "../../interfaces/IVerifierWrapper.sol";
import {DichotomousWrapper} from "../../verifier-wrappers/DichotomousWrapper.sol";
import {StepBeacon} from "./StepBeacon.sol";

contract DichotomousBeaconFactory {
    event BeaconCreated(address beacon, address verifier);

    function createBeacon(
        IHalo2Verifier verifier,
        uint256 initialData,
        uint32 initialCardinalityNext
    )
        external
        returns (address)
    {
        IVerifierWrapper verifierWrapper = new DichotomousWrapper(verifier);
        address beacon = address(new StepBeacon(verifierWrapper, initialData, initialCardinalityNext));
        emit BeaconCreated(beacon, address(verifier));
        return beacon;
    }
}
