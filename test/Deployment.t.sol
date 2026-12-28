// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeploySepolia, DadPoolFactory} from "../script/DeploySepolia.s.sol";

contract DeploymentTest is Test {
    DeploySepolia private script;
    address private operator = makeAddr("Smoke operator");
    bytes32 private constant DID = keccak256("did:web:smoke.example");

    function setUp() public {
        vm.chainId(11_155_111);
        script = new DeploySepolia();
    }

    function testStandaloneSepoliaRehearsal() public {
        DeploySepolia.Deployment memory d = script.run(operator, DID, 30);
        assertEq(d.factory.allPoolsLength(), 1);
        assertEq(d.factory.allPools(0), address(d.pool));
        assertEq(d.a.name(), "MockReserveA");
        assertEq(d.a.symbol(), "MRA");
        assertEq(d.b.name(), "MockReserveB");
        assertEq(d.b.symbol(), "MRB");
        assertEq(d.a.totalSupply(), 1_000_000 ether);
        assertEq(d.b.totalSupply(), 1_000_000 ether);
        assertEq(d.pool.balanceOf(operator), 0);
        assertEq(d.a.balanceOf(address(d.pool)), 1_010);
        assertEq(d.b.balanceOf(address(d.pool)), 991);
        script.checkSmoke(d, operator, DID, 30);
        vm.expectRevert(abi.encodeWithSelector(DeploySepolia.SmokeCheckFailed.selector, bytes32("configuration")));
        script.checkSmoke(d, operator, DID, 31);
    }

    function testExistingFactoryRehearsal() public {
        DadPoolFactory registry = new DadPoolFactory{salt: keccak256("launch rehearsal")}();
        DeploySepolia.Deployment memory first = script.runWithFactory(registry, operator, DID, 0);
        DeploySepolia.Deployment memory second = script.runWithFactory(registry, operator, DID, 100);
        assertEq(registry.allPoolsLength(), 2);
        assertNotEq(address(first.pool), address(second.pool));
        assertNotEq(address(first.a), address(second.a));
        assertEq(address(second.factory), address(registry));
        script.checkSmoke(first, operator, DID, 0);
        script.checkSmoke(second, operator, DID, 100);
    }

    function testRejectBadChainAndParametersBeforeDeployment() public {
        vm.expectRevert("invalid config");
        script.run(operator, DID, 101);
        vm.expectRevert("invalid config");
        script.run(address(0), DID, 0);
        vm.expectRevert("invalid config");
        script.run(operator, bytes32(0), 30);
        vm.expectRevert("missing factory");
        script.runWithFactory(DadPoolFactory(operator), operator, DID, 1);
        vm.chainId(1);
        vm.expectRevert("Sepolia only");
        script.run(operator, DID, 30);
    }

    function testSmokeVerificationRejectsWrongChainOperatorAndDid() public {
        DeploySepolia.Deployment memory d = script.run(operator, DID, 100);
        vm.expectRevert(abi.encodeWithSelector(DeploySepolia.SmokeCheckFailed.selector, bytes32("registration")));
        script.checkSmoke(d, address(this), DID, 100);
        vm.expectRevert(abi.encodeWithSelector(DeploySepolia.SmokeCheckFailed.selector, bytes32("configuration")));
        script.checkSmoke(d, operator, keccak256("did:web:elsewhere.example"), 100);
        vm.chainId(1);
        vm.expectRevert("Sepolia only");
        script.checkSmoke(d, operator, DID, 100);
    }

    function testSmokeVerificationDetectsOneUnitOfUnusedApprovalOrExcess() public {
        DeploySepolia.Deployment memory d = script.run(operator, DID, 1);
        vm.prank(operator);
        d.b.approve(address(d.pool), 1);
        vm.expectRevert(abi.encodeWithSelector(DeploySepolia.SmokeCheckFailed.selector, bytes32("allowances")));
        script.checkSmoke(d, operator, DID, 1);

        vm.startPrank(operator);
        d.b.approve(address(d.pool), 0);
        d.a.transfer(address(d.pool), 1);
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(DeploySepolia.SmokeCheckFailed.selector, bytes32("balances")));
        script.checkSmoke(d, operator, DID, 1);
        vm.prank(operator);
        assertEq(d.pool.collectExcess(address(d.a)), 1);
        script.checkSmoke(d, operator, DID, 1);
    }
}
