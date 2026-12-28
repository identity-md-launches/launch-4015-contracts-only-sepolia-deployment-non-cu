// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DadPool} from "../src/DadPool.sol";

/// @dev Use inequalities to check rounding independently of the pool's division algorithms.
abstract contract PoolBounds is Test {
    function _assertMaximalQuote(uint256 x, uint256 y, uint256 amount, uint256 out, uint16 fee) internal pure {
        assertLt(out, y);
        uint256 adjustedX = (x + amount) * 10_000 - amount * fee;
        assertGe(adjustedX * (y - out), x * y * 10_000, "output exceeds fee-adjusted product");
        assertLt(adjustedX * (y - out - 1), x * y * 10_000, "another output unit fits");
    }

    /// @dev For an initialized pool, both inputs must be minimal and at least one budget must limit issuance.
    function _checkedPreview(DadPool market, uint256 maxA, uint256 maxB)
        internal
        view
        returns (uint256 costA, uint256 costB, uint256 shares)
    {
        (uint256 x, uint256 y) = market.getReserves();
        uint256 supply = market.totalSupply();
        (costA, costB, shares) = market.previewAddLiquidity(maxA, maxB);
        assertGt(shares, 0);
        assertTrue(maxA * supply < (shares + 1) * x || maxB * supply < (shares + 1) * y, "another share fits");
        _checkCost(costA, maxA, x, supply, shares);
        _checkCost(costB, maxB, y, supply, shares);
    }

    function _checkCost(uint256 cost, uint256 budget, uint256 reserve, uint256 supply, uint256 shares) private pure {
        assertGt(cost, 0);
        assertLe(cost, budget);
        assertGe(cost * supply, reserve * shares, "existing shares diluted");
        assertLt((cost - 1) * supply, reserve * shares, "input exceeds minimum backing");
    }
}
