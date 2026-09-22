// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {PostconditionsBase} from "../../invariant/handlers/postconditions/PostconditionsBase.sol";
import {Errors} from "src/libraries/Errors.sol";

contract UnwrapHarness is PostconditionsBase {
    function unwrapPublic(bytes memory data) external pure returns (bytes memory) {
        return _unwrapRevert(data);
    }

    function checkPublic(bytes memory data, bytes4[] memory allowed) external {
        _checkAllowedError(false, data, allowed);
    }

    function unexpected() external view returns (bool) {
        return unexpectedRevert;
    }
}

contract PostconditionsUnwrapTest is Test {
    UnwrapHarness internal harness;

    function setUp() public {
        harness = new UnwrapHarness();
    }

    function test_unwrap_plainSelector() public view {
        bytes memory inner = abi.encodeWithSelector(Errors.MarginRatioTooLow.selector);
        bytes memory got = harness.unwrapPublic(inner);
        assertEq(got, inner);
    }

    function test_unwrap_wrappedInnerSelector() public view {
        bytes memory inner = abi.encodeWithSelector(Errors.MarginRatioTooLow.selector);
        bytes memory wrapped = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(this), bytes4(0x12345678), inner, bytes("")
        );
        bytes memory got = harness.unwrapPublic(wrapped);
        assertEq(got, inner);
    }

    function test_unwrap_nestedWrap() public view {
        bytes memory inner = abi.encodeWithSelector(Errors.NotLiquidatable.selector);
        bytes memory once = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(this), bytes4(0x11111111), inner, bytes("")
        );
        bytes memory twice = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(this), bytes4(0x22222222), once, bytes("")
        );
        bytes memory got = harness.unwrapPublic(twice);
        assertEq(got, inner);
    }

    function test_unwrap_panicIsNotAllowlisted() public {
        bytes memory panic = abi.encodeWithSignature("Panic(uint256)", uint256(0x11));
        bytes memory wrapped = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(this), bytes4(0x12345678), panic, bytes("")
        );
        bytes4[] memory allowed = new bytes4[](1);
        allowed[0] = Errors.MarginRatioTooLow.selector;
        harness.checkPublic(wrapped, allowed);
        assertTrue(harness.unexpected());
    }

    function test_check_wrappedAllowlistedInnerPasses() public {
        bytes memory inner = abi.encodeWithSelector(Errors.MarginRatioTooLow.selector);
        bytes memory wrapped = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(this), bytes4(0x12345678), inner, bytes("")
        );
        bytes4[] memory allowed = new bytes4[](1);
        allowed[0] = Errors.MarginRatioTooLow.selector;
        harness.checkPublic(wrapped, allowed);
        assertFalse(harness.unexpected());
    }

    function test_check_wrappedErrorSelectorItselfIsUnexpected() public {
        bytes memory inner = abi.encodeWithSelector(bytes4(0xdeadbeef));
        bytes memory wrapped = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(this), bytes4(0x12345678), inner, bytes("")
        );
        bytes4[] memory allowed = new bytes4[](1);
        allowed[0] = CustomRevert.WrappedError.selector;
        harness.checkPublic(wrapped, allowed);
        assertTrue(harness.unexpected());
    }
}
