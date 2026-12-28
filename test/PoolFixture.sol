// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";
import {MockReserveA, MockReserveB} from "../script/MockReserves.sol";

abstract contract PoolFixture is Test {
    DadPoolFactory internal factory;
    DadPool internal pool;
    MockReserveA internal a;
    MockReserveB internal b;

    address internal alice = makeAddr("Alice");
    address internal bob = makeAddr("Bob");
    address internal treasury = makeAddr("Pool-local recipient");
    bytes32 internal constant DID = keccak256("did:web:community.example");

    function setUp() public virtual {
        factory = new DadPoolFactory();
        a = new MockReserveA(alice);
        b = new MockReserveB(alice);
        vm.startPrank(alice);
        a.transfer(bob, 400_000 ether);
        b.transfer(bob, 400_000 ether);
        vm.stopPrank();
        pool = _create(30, treasury);
    }

    function _create(uint16 fee, address recipient) internal returns (DadPool) {
        return DadPool(factory.createPool(address(a), address(b), fee, recipient, DID, "Garden", "GRDN"));
    }

    function _add(address who, uint256 maxA, uint256 maxB) internal returns (uint256 minted) {
        vm.startPrank(who);
        a.approve(address(pool), maxA);
        b.approve(address(pool), maxB);
        minted = pool.addLiquidity(maxA, maxB, 1, block.timestamp);
        vm.stopPrank();
    }

    function _trade(address who, bool aIn, uint256 amountIn) internal returns (uint256 out) {
        address tokenIn = aIn ? address(a) : address(b);
        uint256 quote = pool.quoteOut(tokenIn, amountIn);
        vm.startPrank(who);
        if (aIn) a.approve(address(pool), amountIn);
        else b.approve(address(pool), amountIn);
        out = pool.swap(tokenIn, amountIn, quote, block.timestamp);
        vm.stopPrank();
        assertEq(out, quote);
    }

    function _assertReserves(uint256 expectedA, uint256 expectedB) internal view {
        (uint256 ra, uint256 rb) = pool.getReserves();
        assertEq(ra, expectedA);
        assertEq(rb, expectedB);
        assertEq(a.balanceOf(address(pool)), ra);
        assertEq(b.balanceOf(address(pool)), rb);
    }
}
