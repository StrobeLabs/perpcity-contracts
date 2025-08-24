// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {IBeacon} from "../../interfaces/IBeacon.sol";
import {ITwap} from "../../interfaces/ITwap.sol";
import {IVerifierWrapper} from "../../interfaces/IVerifierWrapper.sol";
import {FixedPoint96} from "../../libraries/FixedPoint96.sol";
import {UintTWAP} from "../../libraries/UintTWAP.sol";
import {MAX_CARDINALITY} from "../../libraries/UintTWAP.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

contract StepBeacon is IBeacon, ITwap {
    using SafeCastLib for *;
    using UintTWAP for UintTWAP.Observation[MAX_CARDINALITY];

    IVerifierWrapper public immutable VERIFIER_WRAPPER;

    int256 public constant MIN_DATA = 0;
    int256 public constant MAX_DATA = 100 * FixedPoint96.INT_Q96; // 100

    uint256 public data; // expected to be scaled by 2^96
    uint256 public timestamp;

    UintTWAP.State public twapState;

    mapping(bytes => bool) public usedProofs;

    constructor(IVerifierWrapper verifierWrapper, uint256 initialData, uint32 initialCardinalityNext) {
        VERIFIER_WRAPPER = verifierWrapper;
        data = initialData;

        (twapState.cardinality, twapState.cardinalityNext) =
            twapState.observations.initialize(block.timestamp.toUint32());

        twapState.cardinalityNext = twapState.observations.grow(twapState.cardinalityNext, initialCardinalityNext);

        (twapState.index, twapState.cardinality) = twapState.observations.write(
            twapState.index, block.timestamp.toUint32(), initialData, twapState.cardinality, twapState.cardinalityNext
        );
    }

    function getData() external view returns (uint256, uint256) {
        return (data, timestamp);
    }

    function updateData(bytes calldata proof, bytes calldata publicSignals) external {
        if (usedProofs[proof]) revert ProofAlreadyUsed(proof, publicSignals);
        usedProofs[proof] = true;

        (bool success, int256 extractedData) = VERIFIER_WRAPPER.verify(proof, publicSignals);
        if (!success) revert InvalidProof(proof, publicSignals);

        int256 newData = int256(data) + extractedData;

        if (newData < MIN_DATA) newData = 0;
        if (newData > MAX_DATA) newData = MAX_DATA;

        data = uint256(newData);
        timestamp = block.timestamp;

        (twapState.index, twapState.cardinality) = twapState.observations.write(
            twapState.index, block.timestamp.toUint32(), data, twapState.cardinality, twapState.cardinalityNext
        );

        emit DataUpdated(data);
    }

    function getTwap(uint32 twapSecondsAgo) external view returns (uint256 twapPrice) {
        if (twapSecondsAgo == 0) return data;

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapSecondsAgo;
        secondsAgos[1] = 0;
        uint256[] memory priceCumulatives = twapState.observations.observe(
            block.timestamp.toUint32(), secondsAgos, data, twapState.index, twapState.cardinality
        );
        return (priceCumulatives[1] - priceCumulatives[0]) / twapSecondsAgo;
    }

    function increaseCardinalityNext(uint32 cardinalityNext)
        external
        returns (uint32 cardinalityNextOld, uint32 cardinalityNextNew)
    {
        cardinalityNextOld = twapState.cardinalityNext;
        cardinalityNextNew = twapState.observations.grow(cardinalityNextOld, cardinalityNext);
        twapState.cardinalityNext = cardinalityNextNew;
    }
}
