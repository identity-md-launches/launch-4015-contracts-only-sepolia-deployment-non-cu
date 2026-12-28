// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolFixture, DadPool} from "./PoolFixture.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract LargeReserve is ERC20 {
    constructor() ERC20("Raw", "RAW") {
        _mint(msg.sender, type(uint112).max);
    }
}

contract SwapTest is PoolFixture {
    function testBothDirectionsCompoundAndSplitOnlyIntoLocalRecipient() public {
        _add(alice, 20 ether, 10 ether);
        uint256 expected = uint256(997) * 10 ether / (20_000 + 997);
        assertEq(pool.quoteOut(address(a), 1 ether), expected);
        uint256 before = b.balanceOf(bob);
        vm.startPrank(bob);
        a.approve(address(pool), 1 ether);
        vm.expectEmit(true, true, false, true, address(pool));
        emit DadPool.Swap(bob, address(a), 1 ether, expected, 0.0015 ether);
        assertEq(pool.swap(address(a), 1 ether, expected, block.timestamp), expected);
        vm.stopPrank();
        assertEq(b.balanceOf(bob) - before, expected);
        assertEq(a.balanceOf(treasury), 0.0015 ether);
        assertEq(b.balanceOf(treasury), 0);
        _assertReserves(20.9985 ether, 10 ether - expected);
        (uint256 ra, uint256 rb) = pool.getReserves();
        uint256 out = _trade(bob, false, 2 ether);
        assertEq(out, 1.994 ether * ra / (rb + 1.994 ether));
        assertEq(b.balanceOf(treasury), 0.003 ether);
        _assertReserves(ra - out, rb + 1.997 ether);
        assertEq(a.balanceOf(address(factory)) + b.balanceOf(address(factory)), 0);
        assertEq(a.balanceOf(address(this)) + b.balanceOf(address(this)), 0);
    }

    function testNoRecipientCompoundsAllAndZeroRatePaysNothing() public {
        pool = _create(100, address(0));
        _add(alice, 10_000, 30_000);
        uint256 out = _trade(bob, false, 10_000);
        assertEq(out, uint256(9_900) * 10_000 / 39_900);
        _assertReserves(10_000 - out, 40_000);
        pool = _create(0, treasury);
        _add(alice, 10_000, 30_000);
        assertEq(_trade(bob, true, 10_000), 15_000);
        _assertReserves(20_000, 15_000);
        assertEq(a.balanceOf(treasury) + b.balanceOf(treasury), 0);
    }

    function testOddFeeAndRecipientTradingAgainstOwnPool() public {
        pool = _create(100, bob);
        _add(alice, 10_000, 10_000);
        uint256 before = a.balanceOf(bob);
        uint256 out = _trade(bob, true, 399);
        assertEq(before - a.balanceOf(bob), 398);
        _assertReserves(10_398, 10_000 - out);
        before = b.balanceOf(bob);
        _trade(bob, false, 199);
        assertEq(before - b.balanceOf(bob), 199);
    }

    function testBadQuoteAndSwapParameters() public {
        vm.warp(100);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.quoteOut(address(a), 100);
        _add(alice, 1_000_000, 10_000);
        vm.expectRevert(DadPool.UnknownToken.selector);
        pool.quoteOut(alice, 1);
        vm.expectRevert(DadPool.UnknownToken.selector);
        pool.swap(address(pool), 100, 1, 100);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.swap(address(a), 0, 0, 100);
        assertEq(pool.quoteOut(address(a), 1), 0);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.swap(address(a), 1, 0, 100);
        vm.expectRevert(DadPool.Expired.selector);
        pool.swap(address(b), 100, 1, 99);
        uint256 quote = pool.quoteOut(address(b), 100);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.swap(address(b), 100, quote + 1, 100);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.quoteOut(address(b), type(uint256).max);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.previewAddLiquidity(type(uint256).max, 1);
        _assertReserves(1_000_000, 10_000);
    }

    function testMaximumBalancesAndIntermediateProducts() public {
        LargeReserve x = new LargeReserve();
        LargeReserve y = new LargeReserve();
        pool = DadPool(factory.createPool(address(x), address(y), 100, treasury, DID, "Raw", "RAW"));
        uint256 max = type(uint112).max;
        x.approve(address(pool), max);
        y.approve(address(pool), max);
        pool.addLiquidity(1, max, 1, block.timestamp);
        uint256 quote = pool.quoteOut(address(x), max - 1);
        uint256 out = pool.swap(address(x), max - 1, quote, block.timestamp);
        assertEq(out, quote);
        (uint256 ra, uint256 rb) = pool.getReserves();
        assertEq(ra, max - (max - 1) / 200);
        assertGe(ra * rb, max);
        assertEq(rb, max - quote);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.previewAddLiquidity(max, max);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.quoteOut(address(x), max - ra + 1);
    }

    function testFuzzQuoteConservationAndK(
        uint96 first,
        uint96 second,
        uint96 rawIn,
        uint16 rawFee,
        bool aIn,
        bool split
    ) public {
        uint16 fee = uint16(bound(rawFee, 0, 100));
        pool = _create(fee, split ? treasury : address(0));
        uint256 x = bound(first, 1 ether, 500_000 ether);
        uint256 y = bound(second, 1 ether, 500_000 ether);
        uint256 amount = bound(rawIn, 1 ether, 300_000 ether);
        _add(alice, aIn ? x : y, aIn ? y : x);
        uint256 supply = pool.totalSupply();
        uint256 out = _trade(bob, aIn, amount);
        uint256 paid = split ? amount * fee / 20_000 : 0;
        uint256 weighted = amount * (10_000 - fee);
        assertEq(out, y * weighted / (x * 10_000 + weighted));
        assertEq(a.balanceOf(treasury) + b.balanceOf(treasury), paid);
        assertEq(pool.totalSupply(), supply);
        (uint256 ra, uint256 rb) = pool.getReserves();
        assertGe(ra * rb, x * y);
        assertEq(aIn ? ra : rb, x + amount - paid);
        assertEq(aIn ? rb : ra, y - out);
        _assertReserves(ra, rb);
    }
}
