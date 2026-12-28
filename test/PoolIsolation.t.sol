// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolFixture, DadPool} from "./PoolFixture.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

contract PoolIsolationTest is PoolFixture {
    function testPrefundingThePredictedAddressCannotPriceOrBlockTheFirstMint() public {
        bytes32 salt = keccak256(abi.encode(bob, uint256(0)));
        bytes memory args = abi.encode(address(a), address(b), uint16(30), treasury, DID);
        address predicted =
            vm.computeCreate2Address(salt, keccak256(bytes.concat(type(DadPool).creationCode, args)), address(factory));
        vm.startPrank(alice);
        a.transfer(predicted, 1 ether);
        b.transfer(predicted, 17 ether);
        vm.stopPrank();

        vm.startPrank(bob);
        vm.expectRevert(DadPool.InvalidFeeRecipient.selector);
        _create(30, address(b));
        assertEq(factory.creatorPoolCount(bob), 0);
        assertFalse(factory.isPool(predicted));
        pool = _create(30, treasury);
        vm.stopPrank();
        assertEq(address(pool), predicted);
        assertEq(factory.creatorPoolCount(bob), 1);
        assertEq(pool.totalSupply(), 0);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.quoteOut(address(a), 10_000);
        vm.expectEmit(true, true, false, true, predicted);
        emit DadPool.ExcessCollected(bob, address(a), 1 ether);
        vm.prank(bob);
        assertEq(pool.collectExcess(address(a)), 1 ether);

        assertEq(_add(alice, 1_001, 1_001), 1);
        assertEq(pool.balanceOf(bob), 0);
        vm.prank(alice);
        pool.removeLiquidity(1, 1, 1, block.timestamp);
        vm.prank(bob);
        assertEq(pool.collectExcess(address(b)), 17 ether);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.collectExcess(address(b));
        _assertReserves(1_000, 1_000);
        assertEq(pool.totalSupply(), pool.balanceOf(pool.LOCK()));
    }

    function testNoRoleOrSiblingApprovalCanMoveAnotherPoolsShares() public {
        _add(alice, 20_000, 20_000);
        DadPool first = pool;
        vm.prank(bob);
        pool = _create(30, treasury);
        _add(alice, 20_000, 20_000);
        vm.prank(alice);
        first.approve(bob, 5_000);

        // The registry, both creators and the fee recipient have the same limits as any other spender.
        address[4] memory callers = [address(factory), address(this), bob, treasury];
        for (uint256 i; i < callers.length; ++i) {
            address caller = callers[i];
            vm.startPrank(caller);
            vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, caller, 0, 1));
            pool.transferFrom(alice, caller, 1);
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.removeLiquidity(1, 0, 0, block.timestamp);
            vm.stopPrank();
        }

        vm.startPrank(bob);
        vm.expectRevert(DadPool.InvalidShareTransfer.selector);
        first.transferFrom(alice, address(factory), 5_000);
        assertEq(first.allowance(alice, bob), 5_000);
        assertTrue(first.transferFrom(alice, bob, 5_000));
        first.removeLiquidity(5_000, 5_000, 5_000, block.timestamp);
        vm.stopPrank();
        assertEq(first.allowance(alice, bob), 0);
        assertEq(first.totalSupply(), 15_000);
        assertEq(pool.balanceOf(alice), 19_000);
        assertEq(pool.totalSupply(), 20_000);
        _assertReserves(20_000, 20_000);
    }

    function testInterveningTradeInvalidatesAllThreeOldMinimums() public {
        _add(alice, 20_000, 20_000);
        (,, uint256 minShares) = pool.previewAddLiquidity(1_000, 1_000);
        uint256 minOut = pool.quoteOut(address(a), 1_000);
        uint256 moved = _trade(bob, true, 5_000);
        assertLt(pool.quoteOut(address(a), 1_000), minOut);
        uint256 walletA = a.balanceOf(alice);
        uint256 walletB = b.balanceOf(alice);
        vm.startPrank(alice);
        a.approve(address(pool), 1_000);
        b.approve(address(pool), 1_000);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.addLiquidity(1_000, 1_000, minShares, block.timestamp);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.swap(address(a), 1_000, minOut, block.timestamp);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(1_000, 1_000, 1_000, block.timestamp);
        vm.stopPrank();
        assertEq(a.balanceOf(alice), walletA);
        assertEq(b.balanceOf(alice), walletB);
        assertEq(a.allowance(alice, address(pool)), 1_000);
        assertEq(b.allowance(alice, address(pool)), 1_000);
        assertEq(pool.balanceOf(alice), 19_000);
        assertEq(pool.totalSupply(), 20_000);
        assertEq(a.balanceOf(treasury), 7);
        _assertReserves(24_993, 20_000 - moved);
    }
}
