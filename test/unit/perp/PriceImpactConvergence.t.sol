// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { IPriceImpact } from "src/interfaces/modules/IPriceImpact.sol";
import { MAX_SQRT_PRICE_X96 } from "src/libraries/Constants.sol";

import { PriceImpactConvergenceBase } from "../../utils/PriceImpactConvergenceBase.sol";

contract PriceImpactBoundaryTest is PriceImpactConvergenceBase {
    function test_openTaker_AdmitsPriceExactlyAtLowerBound() public {
        (, uint160 sqrtBefore,, uint128 liquidity) = perp.poolState();
        uint256 size = 10_000;
        uint160 lower = SqrtPriceMath.getNextSqrtPriceFromAmount0RoundingUp(sqrtBefore, liquidity, size, true);
        vm.mockCall(
            address(priceImpact),
            abi.encodeWithSelector(IPriceImpact.sqrtPriceBounds.selector),
            abi.encode(uint256(lower), uint256(MAX_SQRT_PRICE_X96))
        );
        perp.touch();

        (, uint256 id) = _open(-int256(size));

        (, uint160 sqrtAfter,,) = perp.poolState();
        assertEq(sqrtAfter, lower, "protocol lower price bound is inclusive");
        assertEq(perp.positions(id).delta.amount0(), -int256(size));
    }
}
