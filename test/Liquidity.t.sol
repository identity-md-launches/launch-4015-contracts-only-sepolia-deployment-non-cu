// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolFixture, DadPool} from "./PoolFixture.sol";

contract LiquidityTest is PoolFixture {
    function testFuzzBootstrapAndFullExitLeaveOnlyTheLock(uint96 rawA, uint96 rawB) public {
        uint256 x = bound(rawA, 1, 600_000 ether);
        uint256 y = bound(rawB, 1, 600_000 ether);
        if (x * y < 1_001 ** 2) {
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.previewAddLiquidity(x, y);
            return;
        }
        uint256 shares = _add(alice, x, y);
        uint256 supply = pool.totalSupply();
        assertEq(shares + 1_000, supply);
        assertLe(supply * supply, x * y);
        assertGt((supply + 1) ** 2, x * y);
        uint256 lockA = (x * 1_000 + supply - 1) / supply;
        uint256 lockB = (y * 1_000 + supply - 1) / supply;
        vm.prank(alice);
        pool.removeLiquidity(shares, x - lockA, y - lockB, block.timestamp);
        _assertReserves(lockA, lockB);
        assertEq(pool.totalSupply(), 1_000);
        assertEq(a.balanceOf(alice) + lockA, 600_000 ether);
        assertEq(b.balanceOf(alice) + lockB, 600_000 ether);
    }

    function testFirstMintUsesGeometricMeanAndPermanentLock() public {
        address lock = pool.LOCK();
        assertEq(lock, address(0xdead));
        assertEq(pool.MINIMUM_LIQUIDITY(), 1_000);
        vm.startPrank(alice);
        a.approve(address(pool), 10_000);
        b.approve(address(pool), 40_000);
        vm.expectEmit(true, false, false, true, address(pool));
        emit DadPool.LiquidityAdded(alice, 10_000, 40_000, 19_000);
        assertEq(pool.addLiquidity(10_000, 40_000, 19_000, block.timestamp), 19_000);
        vm.stopPrank();
        assertEq(pool.totalSupply(), 20_000);
        assertEq(pool.balanceOf(alice), 19_000);
        assertEq(pool.balanceOf(lock), 1_000);
        _assertReserves(10_000, 40_000);

        vm.startPrank(lock);
        vm.expectRevert(DadPool.InvalidShareTransfer.selector);
        pool.transfer(bob, 1);
        vm.expectRevert(DadPool.InvalidShareTransfer.selector);
        pool.removeLiquidity(1_000, 1, 1, block.timestamp);
        vm.stopPrank();

        vm.startPrank(alice);
        vm.expectRevert(DadPool.InvalidShareTransfer.selector);
        pool.transfer(lock, 1);
        vm.expectRevert(DadPool.InvalidShareTransfer.selector);
        pool.transfer(address(pool), 1);
        vm.expectRevert(DadPool.InvalidShareTransfer.selector);
        pool.transfer(address(factory), 1);
        vm.stopPrank();
        assertEq(pool.balanceOf(lock), 1_000);
    }

    function testFirstMintThresholdAndZeroShares() public {
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.addLiquidity(0, 1, 0, block.timestamp);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.addLiquidity(1, 0, 0, block.timestamp);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.addLiquidity(1_000, 1_000, 0, block.timestamp);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.addLiquidity(1, 1_002_000, 0, block.timestamp);
        assertEq(_add(alice, 1, 1_002_001), 1);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.addLiquidity(1, 1, 0, block.timestamp);

        // Dust shares remain redeemable despite the skew and an A leg rounding to zero.
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(1, 0, 1_001, block.timestamp);
        assertEq(outA, 0);
        assertEq(outB, 1_001);
        assertEq(pool.totalSupply(), 1_000);
        _assertReserves(1, 1_001_000);
    }

    function testSecondDepositPullsOnlyRoundedProportionalInputs() public {
        _add(alice, 10_000, 40_000);
        (uint256 amountA, uint256 amountB, uint256 shares) = pool.previewAddLiquidity(1_000, 1_999);
        assertEq(amountA, 500);
        assertEq(amountB, 1_998);
        assertEq(shares, 999);
        uint256 beforeA = a.balanceOf(bob);
        uint256 beforeB = b.balanceOf(bob);
        assertEq(_add(bob, 1_000, 1_999), shares);
        assertEq(beforeA - a.balanceOf(bob), amountA);
        assertEq(beforeB - b.balanceOf(bob), amountB);
        assertEq(pool.totalSupply(), 20_999);
        _assertReserves(10_500, 41_998);

        vm.prank(bob);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(shares, 499, 1_998, block.timestamp);
        assertEq(outA, 499);
        assertEq(outB, 1_998);
        assertEq(pool.balanceOf(bob), 0);
        _assertReserves(10_001, 40_000);

        vm.prank(alice);
        pool.removeLiquidity(19_000, 9_500, 38_000, block.timestamp);
        _assertReserves(501, 2_000);
        assertEq(pool.totalSupply(), 1_000);
        assertEq(_add(bob, 501, 2_000), 1_000);
        assertEq(pool.balanceOf(pool.LOCK()), 1_000);
        _assertReserves(1_002, 4_000);
    }

    function testTransferableReceiptsOnlyHolderCanRedeem() public {
        _add(alice, 20_000, 20_000);
        vm.prank(alice);
        pool.approve(bob, 8_000);
        vm.startPrank(bob);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.removeLiquidity(1, 0, 0, block.timestamp);
        assertTrue(pool.transferFrom(alice, bob, 8_000));
        assertEq(pool.allowance(alice, bob), 0);
        assertEq(pool.totalSupply(), 20_000);
        vm.expectRevert();
        pool.transferFrom(alice, bob, 1);
        vm.expectEmit(true, false, false, true, address(pool));
        emit DadPool.LiquidityRemoved(bob, 8_000, 8_000, 8_000);
        pool.removeLiquidity(8_000, 8_000, 8_000, block.timestamp);
        vm.stopPrank();
        vm.prank(alice);
        pool.removeLiquidity(11_000, 11_000, 11_000, block.timestamp);
        assertEq(pool.totalSupply(), 1_000);
        _assertReserves(1_000, 1_000);
    }

    function testSlippageAndDeadlineGuardsDoNotMoveFunds() public {
        vm.warp(500);
        vm.startPrank(alice);
        a.approve(address(pool), 20_000);
        b.approve(address(pool), 20_000);
        vm.expectRevert(DadPool.Expired.selector);
        pool.addLiquidity(10_000, 10_000, 1, 499);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.addLiquidity(10_000, 10_000, 9_001, 500);
        _assertReserves(0, 0);
        assertEq(pool.totalSupply(), 0);
        pool.addLiquidity(10_000, 10_000, 9_000, 500);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.addLiquidity(1_000, 9_000, 1_001, 500);
        vm.expectRevert(DadPool.Expired.selector);
        pool.removeLiquidity(1_000, 1, 1, 499);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.removeLiquidity(0, 0, 0, 500);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.removeLiquidity(9_001, 0, 0, 500);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(1_000, 1_001, 0, 500);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(1_000, 0, 1_001, 500);
        vm.stopPrank();
        assertEq(pool.balanceOf(alice), 9_000);
        _assertReserves(10_000, 10_000);
    }

    function testMissingSecondAllowanceRollsBackFirstTransferAndMint() public {
        vm.startPrank(alice);
        a.approve(address(pool), 5_000);
        vm.expectRevert();
        pool.addLiquidity(5_000, 5_000, 4_000, block.timestamp);
        vm.stopPrank();
        assertEq(pool.totalSupply(), 0);
        assertEq(a.allowance(alice, address(pool)), 5_000);
        _assertReserves(0, 0);
    }

    function testDirectSendsAreIsolatedAndOnlyExcessIsCollectible() public {
        vm.prank(alice);
        a.transfer(address(pool), 5 ether);
        _add(alice, 10 ether, 10 ether);
        vm.prank(bob);
        b.transfer(address(pool), 1);
        uint256 quote = pool.quoteOut(address(a), 1 ether);
        assertEq(_trade(bob, true, 1 ether), quote);
        vm.prank(alice);
        pool.removeLiquidity(1 ether, 1, 1, block.timestamp);
        (uint256 ra, uint256 rb) = pool.getReserves();
        assertEq(a.balanceOf(address(pool)) - ra, 5 ether);
        assertEq(b.balanceOf(address(pool)) - rb, 1);
        uint256 before = a.balanceOf(bob);
        vm.startPrank(bob);
        assertEq(pool.collectExcess(address(a)), 5 ether);
        assertEq(pool.collectExcess(address(b)), 1);
        assertEq(a.balanceOf(bob), before + 5 ether);
        vm.expectRevert(DadPool.UnknownToken.selector);
        pool.collectExcess(address(pool));
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.collectExcess(address(b));
        vm.stopPrank();
        _assertReserves(ra, rb);
    }
}
