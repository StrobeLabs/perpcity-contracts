// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {IHalo2Verifier} from "../interfaces/IHalo2Verifier.sol";
import {IVerifierWrapper} from "../interfaces/IVerifierWrapper.sol";
import {FixedPoint96} from "../libraries/FixedPoint96.sol";

// this wrapper calls a Halo2Verifier generated from EZKL
// it returns false insteade of reverting if the proof is invalid
// it also extracts data from the publicSignals
contract DichotomousWrapper is IVerifierWrapper {
    IHalo2Verifier public immutable VERIFIER; // the Halo2Verifier generated from EZKL

    uint256 public constant ONE_HALF = 4096; // 0.5, scaled by 2^13

    constructor(IHalo2Verifier verifier) {
        VERIFIER = verifier;
    }

    // takes proof and abi.encoded publicSignals
    // expects public signals of length 1 with output as the only public signal
    function verify(
        bytes calldata proof,
        bytes calldata publicSignals
    )
        external
        view
        returns (bool success, int256 data)
    {
        // decode publicSignals
        uint256[] memory decodedPublicSignals = abi.decode(publicSignals, (uint256[]));

        if (decodedPublicSignals[0] > ONE_HALF) {
            // if output is greater than 0.5, data is 1
            data = FixedPoint96.INT_Q96;
        } else if (decodedPublicSignals[0] < ONE_HALF) {
            // if output is less than 0.5, data is -1
            data = -FixedPoint96.INT_Q96;
        }
        // else data stays 0

        // try to verify the proof
        try VERIFIER.verifyProof(proof, decodedPublicSignals) returns (bool) {
            // if verifyProof does not revert, success is true
            success = true;
        } catch {} // if revert, success is false
    }
}
