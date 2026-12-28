// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolFixture} from "./PoolFixture.sol";
import {WalletGas} from "./WalletGas.sol";

contract PoolWalletGasTest is PoolFixture, WalletGas {
    function testWalletGasRegistration() public {
        assertSameAtWalletGas(
            alice,
            address(factory),
            abi.encodeCall(factory.createPool, (address(b), address(a), 100, treasury, DID, "Garden", "GRDN"))
        );
    }

    function testWalletGasFirstMintAndImbalancedDeposit() public {
        vm.startPrank(alice);
        a.approve(address(pool), 10 ether);
        b.approve(address(pool), 40 ether);
        vm.stopPrank();
        assertSameAtWalletGas(
            alice,
            address(pool),
            abi.encodeCall(pool.addLiquidity, (10 ether, 40 ether, 20 ether - 1_000, vm.getBlockTimestamp()))
        );

        _add(bob, 5 ether, 5 ether);
        assertSameAtWalletGas(
            alice,
            address(pool),
            abi.encodeCall(pool.addLiquidity, (10 ether, 40 ether, 10 ether, vm.getBlockTimestamp()))
        );
    }

    function testWalletGasSwapPaysFeeAndOutput() public {
        _add(alice, 10 ether, 40 ether);
        vm.prank(bob);
        b.approve(address(pool), 1 ether);
        uint256 out = pool.quoteOut(address(b), 1 ether);
        assertSameAtWalletGas(
            bob, address(pool), abi.encodeCall(pool.swap, (address(b), 1 ether, out, block.timestamp))
        );
    }

    function testWalletGasFullExitAndExcessCollection() public {
        uint256 shares = _add(alice, 10 ether, 10 ether);
        vm.prank(bob);
        a.transfer(address(pool), 1);
        assertSameAtWalletGas(
            alice, address(pool), abi.encodeCall(pool.removeLiquidity, (shares, shares, shares, block.timestamp))
        );
        assertSameAtWalletGas(bob, address(pool), abi.encodeCall(pool.collectExcess, (address(a))));
    }
}
