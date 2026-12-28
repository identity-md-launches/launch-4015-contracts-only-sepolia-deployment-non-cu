// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolFixture, DadPool} from "./PoolFixture.sol";
import {PoolBounds} from "./PoolBounds.sol";
import {LargeReserve} from "./Swap.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract PoolRoundingTest is PoolFixture, PoolBounds {
    uint256 private constant MAX = type(uint112).max;

    function _largePool(uint16 fee) private returns (LargeReserve x, LargeReserve y) {
        x = new LargeReserve();
        y = new LargeReserve();
        pool = DadPool(factory.createPool(address(x), address(y), fee, treasury, DID, "Raw units", "RAW"));
        x.approve(address(pool), MAX);
        y.approve(address(pool), MAX);
    }

    function testExactReserveCapThenRedeemAllCirculatingShares() public {
        (LargeReserve x, LargeReserve y) = _largePool(100);
        assertEq(pool.addLiquidity(MAX - 1, MAX - 1, MAX - 1_001, block.timestamp), MAX - 1_001);
        assertEq(pool.addLiquidity(1, 1, 1, block.timestamp), 1);
        assertEq(pool.totalSupply(), MAX);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.addLiquidity(1, 1, 0, block.timestamp);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.swap(address(y), 1, 0, block.timestamp);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.swap(address(x), type(uint256).max, 0, block.timestamp);

        uint256 circulating = MAX - 1_000;
        pool.removeLiquidity(circulating, circulating, circulating, block.timestamp);
        assertEq(x.balanceOf(address(this)), circulating);
        assertEq(y.balanceOf(address(this)), circulating);
        assertEq(x.balanceOf(address(pool)), 1_000);
        assertEq(y.balanceOf(address(pool)), 1_000);
        assertEq(pool.totalSupply(), 1_000);
        assertEq(pool.balanceOf(pool.LOCK()), 1_000);
    }

    /// @dev The quoted payout must be feasible and one more unit must violate the fee-adjusted product.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzzQuoteIsMaximalAtFullReservePrecision(uint112 rawX, uint112 rawY, uint112 rawIn, uint16 rawFee)
        public
    {
        uint16 fee = uint16(bound(rawFee, 0, 100));
        (LargeReserve input, LargeReserve output) = _largePool(fee);
        uint256 x = bound(rawX, 1, MAX - 1);
        uint256 y = bound(rawY, 1_002_000 / x + 1, MAX);
        uint256 amount = bound(rawIn, 1, MAX - x);
        pool.addLiquidity(x, y, 1, block.timestamp);

        uint256 out = pool.quoteOut(address(input), amount);
        _assertMaximalQuote(x, y, amount, out, fee);
        if (amount > 1) assertGe(out, pool.quoteOut(address(input), amount - 1));

        if (out == 0) {
            vm.expectRevert(DadPool.Slippage.selector);
            pool.swap(address(input), amount, 0, block.timestamp);
            assertEq(input.allowance(address(this), address(pool)), MAX - x);
            assertEq(input.balanceOf(address(pool)), x);
        } else {
            assertEq(pool.swap(address(input), amount, out, block.timestamp), out);
            assertEq(input.balanceOf(treasury), amount * fee / 20_000);
            assertEq(input.balanceOf(address(pool)) + input.balanceOf(treasury), x + amount);
        }
        assertEq(output.balanceOf(address(pool)), y - out);
        (uint256 nextX, uint256 nextY) = pool.getReserves();
        assertGe(nextX * nextY, x * y);
        assertEq(nextX, input.balanceOf(address(pool)));
        assertEq(nextY, output.balanceOf(address(pool)));
    }

    function testOneWeiCanBuyOutputBeforeFeeIsPayable() public {
        pool = _create(1, treasury);
        _add(alice, 1_000, 5_000);
        assertEq(_trade(bob, true, 1), 4);
        _assertReserves(1_001, 4_996);
        _trade(bob, true, 19_999);
        assertEq(a.balanceOf(treasury), 0);
        _trade(bob, true, 20_000);
        assertEq(a.balanceOf(treasury), 1);
    }

    function testFuzzRepeatedDepositsCannotExtractRoundingDust(uint64 rawX, uint64 rawY, uint64 rawA, uint64 rawB)
        public
    {
        uint256 x = bound(rawX, 1, 1 ether);
        uint256 y = bound(rawY, 1_002_000 / x + 1, 1 ether);
        _add(alice, x, y);
        uint256 supply = pool.totalSupply();
        // Allow one unit of reserve growth per cycle so even the smallest budget can always buy a share.
        uint256 maxA = bound(rawA, (x + 7) / supply + 1, 1 ether);
        uint256 maxB = bound(rawB, (y + 7) / supply + 1, 1 ether);
        for (uint256 i; i < 8; ++i) {
            _depositAndExit(maxA, maxB);
            assertEq(pool.totalSupply(), supply);
            assertEq(pool.balanceOf(bob), 0);
        }
        assertEq(pool.balanceOf(alice), supply - 1_000);
        assertEq(pool.balanceOf(pool.LOCK()), 1_000);
    }

    function _depositAndExit(uint256 maxA, uint256 maxB) private {
        (uint256 x, uint256 y) = pool.getReserves();
        (uint256 costA, uint256 costB, uint256 shares) = _checkedPreview(pool, maxA, maxB);

        uint256 beforeA = a.balanceOf(bob);
        uint256 beforeB = b.balanceOf(bob);
        assertEq(_add(bob, maxA, maxB), shares);
        assertEq(a.balanceOf(bob), beforeA - costA);
        assertEq(b.balanceOf(bob), beforeB - costB);
        vm.prank(bob);
        pool.removeLiquidity(shares, 0, 0, block.timestamp);
        // The deposit rounds up and the redemption rounds down. At most one unit per leg stays with LPs.
        assertLe(a.balanceOf(bob), beforeA);
        assertLe(b.balanceOf(bob), beforeB);
        uint256 dustA = beforeA - a.balanceOf(bob);
        uint256 dustB = beforeB - b.balanceOf(bob);
        assertLe(dustA, 1);
        assertLe(dustB, 1);
        _assertReserves(x + dustA, y + dustB);
    }

    function testFuzzReverseSwapCannotPayMoreThanTheOriginalInput(
        uint64 rawX,
        uint64 rawY,
        uint64 rawIn,
        uint16 rawFee,
        bool aIn,
        bool split
    ) public {
        pool = _create(uint16(bound(rawFee, 0, 100)), split ? treasury : address(0));
        uint256 x = bound(rawX, 1e9, 1e15);
        uint256 y = bound(rawY, 1e9, 1e15);
        uint256 amount = bound(rawIn, 1e9, 1e15);
        _add(alice, x, y);
        IERC20 input = aIn ? IERC20(a) : IERC20(b);
        IERC20 output = aIn ? IERC20(b) : IERC20(a);
        uint256 beforeIn = input.balanceOf(bob);
        uint256 beforeOut = output.balanceOf(bob);
        uint256 supply = pool.totalSupply();
        uint256 received = _trade(bob, aIn, amount);
        uint256 returned = _trade(bob, !aIn, received);
        assertLe(returned + input.balanceOf(treasury), amount);
        assertEq(input.balanceOf(bob), beforeIn - amount + returned);
        assertEq(output.balanceOf(bob), beforeOut);
        assertEq(pool.totalSupply(), supply);
        (uint256 nextA, uint256 nextB) = pool.getReserves();
        assertGe(nextA * nextB, x * y);
    }
}
