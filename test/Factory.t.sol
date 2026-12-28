// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolFixture, DadPool, DadPoolFactory} from "./PoolFixture.sol";

// Keep expected constructor reverts inside a normal external call. A dynamically linked
// deployment in the test itself can exit the test at its first expected revert.
contract StandalonePoolDeployer {
    function deploy(address a, address b, uint16 fee, address recipient, bytes32 did) external {
        new DadPool(a, b, fee, recipient, did);
    }
}

contract FactoryTest is PoolFixture {
    function testPermissionlessRegistrationAndFixedReceiptIdentity() public {
        assertEq(factory.symbol(), "DPFL");
        assertEq(factory.totalSupply(), 0);
        assertEq(factory.allPoolsLength(), 1);
        assertEq(factory.allPools(0), address(pool));
        assertTrue(factory.isPool(address(pool)));
        assertFalse(factory.isPool(address(a)));
        assertEq(pool.factory(), address(factory));
        assertEq(pool.name(), "D@D Liquidity Share");
        assertEq(pool.symbol(), "DLP");
        assertEq(pool.decimals(), 18);
        assertEq(pool.totalSupply(), 0);
        assertEq(pool.balanceOf(pool.LOCK()), 0);
        assertEq(pool.swapFeeBps(), 30);
        assertEq(pool.feeRecipient(), treasury);
        assertEq(pool.dadDidHash(), DID);
        _assertReserves(0, 0);

        bytes32 salt = keccak256(abi.encode(bob, uint256(0)));
        bytes memory args = abi.encode(address(b), address(a), uint16(100), bob, DID);
        address predicted =
            vm.computeCreate2Address(salt, keccak256(bytes.concat(type(DadPool).creationCode, args)), address(factory));
        vm.expectEmit(true, true, true, true, address(factory));
        emit DadPoolFactory.PoolCreated(predicted, DID, bob, address(b), address(a), 100, bob, "Other", "ORG");
        vm.prank(bob);
        address created = factory.createPool(address(b), address(a), 100, bob, DID, "Other", "ORG");
        assertEq(created, predicted);
        assertEq(factory.allPools(1), created);
        (address creator, string memory name, string memory ticker) = factory.listings(created);
        assertEq(creator, bob);
        assertEq(name, "Other");
        assertEq(ticker, "ORG");
        assertEq(DadPool(created).tokenA(), address(b));
        assertEq(DadPool(created).tokenB(), address(a));
        assertEq(DadPool(created).symbol(), "DLP");
    }

    function testUnrelatedCreationsDoNotChangeAPredictedPoolAddress() public {
        uint256 snapshot = vm.snapshotState();
        vm.prank(alice);
        DadPool simulated = _create(30, treasury);
        assertTrue(vm.revertToState(snapshot));
        vm.prank(bob);
        DadPool unrelated = _create(30, treasury);
        vm.startPrank(alice);
        DadPool actual = _create(30, treasury);
        DadPool another = _create(30, treasury);
        vm.stopPrank();
        assertEq(address(simulated), address(actual));
        assertNotEq(address(actual), address(unrelated));
        assertNotEq(address(another), address(actual));
        assertEq(factory.creatorPoolCount(alice), 2);
        assertEq(factory.creatorPoolCount(bob), 1);
    }

    function testIdenticalPairAndDidCannotBeSquattedOrShareBalances() public {
        _add(alice, 1_000 ether, 2_000 ether);
        DadPool first = pool;
        vm.prank(bob);
        pool = _create(0, address(0));
        assertNotEq(address(first), address(pool));
        _assertReserves(0, 0);
        _add(bob, 500 ether, 500 ether);
        _trade(alice, true, 10 ether);
        assertEq(a.balanceOf(treasury), 0);
        assertEq(pool.balanceOf(alice), 0);
        pool = first;
        _assertReserves(1_000 ether, 2_000 ether);
        assertEq(first.balanceOf(bob), 0);
        assertEq(factory.allPoolsLength(), 2);
    }

    function testInvalidPairAndMetadataCannotRegister() public {
        vm.expectRevert(abi.encodeWithSelector(DadPoolFactory.InvalidReserve.selector, address(0)));
        factory.createPool(address(0), address(b), 30, treasury, DID, "Name", "T");
        vm.expectRevert(abi.encodeWithSelector(DadPoolFactory.InvalidReserve.selector, bob));
        factory.createPool(address(a), bob, 30, treasury, DID, "Name", "T");
        vm.expectRevert(DadPool.InvalidPair.selector);
        factory.createPool(address(a), address(a), 0, treasury, DID, "Name", "T");
        vm.expectRevert(DadPool.MissingDid.selector);
        factory.createPool(address(a), address(b), 0, treasury, bytes32(0), "Name", "T");
        vm.expectRevert(DadPoolFactory.MissingLabel.selector);
        factory.createPool(address(a), address(b), 0, treasury, DID, "", "T");
        vm.expectRevert(DadPoolFactory.MissingLabel.selector);
        factory.createPool(address(a), address(b), 0, treasury, DID, "Name", "");
        assertEq(factory.allPoolsLength(), 1);
    }

    function testStandalonePoolEnforcesPairAndFeeWithoutRegistry() public {
        StandalonePoolDeployer deployer = new StandalonePoolDeployer();
        address predicted = vm.computeCreateAddress(address(deployer), vm.getNonce(address(deployer)));
        vm.expectRevert(DadPool.InvalidPair.selector);
        deployer.deploy(address(0), address(b), 30, treasury, DID);
        vm.expectRevert(DadPool.InvalidPair.selector);
        deployer.deploy(address(a), address(0), 30, treasury, DID);
        vm.expectRevert(DadPool.InvalidPair.selector);
        deployer.deploy(predicted, address(b), 30, treasury, DID);
        vm.expectRevert(DadPool.InvalidPair.selector);
        deployer.deploy(address(a), predicted, 30, treasury, DID);
        vm.expectRevert(DadPool.FeeTooHigh.selector);
        deployer.deploy(address(a), address(b), 101, treasury, DID);
        vm.expectRevert(DadPool.InvalidFeeRecipient.selector);
        deployer.deploy(address(a), address(b), 30, address(b), DID);
    }

    function testInvalidFeeDestinationsAndCap() public {
        StandalonePoolDeployer deployer = new StandalonePoolDeployer();
        address predicted = vm.computeCreateAddress(address(deployer), vm.getNonce(address(deployer)));
        vm.expectRevert(DadPool.InvalidFeeRecipient.selector);
        deployer.deploy(address(a), address(b), 1, predicted, DID);
        vm.expectRevert(DadPool.InvalidFeeRecipient.selector);
        _create(1, address(factory));
        vm.expectRevert(DadPool.InvalidFeeRecipient.selector);
        _create(1, address(a));
        vm.expectRevert(DadPool.FeeTooHigh.selector);
        _create(101, treasury);
        vm.expectRevert(DadPool.FeeTooHigh.selector);
        _create(type(uint16).max, treasury);
        assertEq(factory.allPoolsLength(), 1);
        assertEq(factory.creatorPoolCount(address(this)), 1);
    }

    function testNoGlobalOrCreatorAuthority() public {
        _add(alice, 2 ether, 3 ether);
        address[4] memory callers = [address(factory), address(this), treasury, bob];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            _noPowers(address(factory));
            _noPowers(address(pool));
            _unavailable(address(factory), abi.encodeWithSignature("transfer(address,uint256)", bob, 1));
            _unavailable(address(factory), abi.encodeWithSignature("approve(address,uint256)", bob, 1));
            _unavailable(address(pool), abi.encodeWithSignature("burn(uint256)", 1));
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.removeLiquidity(1, 0, 0, block.timestamp);
            vm.expectRevert(DadPool.ZeroAmount.selector);
            pool.collectExcess(address(a));
            vm.stopPrank();
        }
        assertEq(pool.swapFeeBps(), 30);
        assertEq(pool.feeRecipient(), treasury);
        _assertReserves(2 ether, 3 ether);
    }

    function _noPowers(address target) private {
        _unavailable(target, abi.encodeWithSignature("owner()"));
        _unavailable(target, abi.encodeWithSignature("admin()"));
        _unavailable(target, abi.encodeWithSignature("pause()"));
        _unavailable(target, abi.encodeWithSignature("upgradeTo(address)", bob));
        _unavailable(target, abi.encodeWithSignature("initialize(address)", bob));
        _unavailable(target, abi.encodeWithSignature("transferOwnership(address)", bob));
        _unavailable(target, abi.encodeWithSignature("mint(address,uint256)", bob, 1));
        _unavailable(target, abi.encodeWithSignature("setSwapFeeBps(uint16)", 1));
        _unavailable(target, abi.encodeWithSignature("setFeeRecipient(address)", bob));
        _unavailable(target, abi.encodeWithSignature("sweep(address,address)", address(a), bob));
    }

    function _unavailable(address target, bytes memory data) private {
        (bool success, bytes memory result) = target.call(data);
        assertFalse(success);
        assertEq(result.length, 0);
    }
}
