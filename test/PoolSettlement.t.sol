// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {DadPoolFactory, DadPool} from "../src/DadPoolFactory.sol";

contract SettlementReserve is ERC20 {
    enum Hook {
        None,
        Observe,
        CollectB,
        CollectBQuietly,
        DonateB,
        ReturnFalse
    }

    address private watched;
    Hook private hook;
    uint256 public observedA;
    uint256 public observedB;
    uint256 public pendingOutputBalance;
    bytes public callbackFailure;

    constructor() ERC20("Settlement reserve", "SR") {
        _mint(msg.sender, 100_000);
    }

    function shrink(address account) external {
        _burn(account, 1);
    }

    function watch(address recipient, Hook action) external {
        watched = recipient;
        hook = action;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        super.transfer(to, amount);
        if (to != watched) return true;
        if (hook == Hook.ReturnFalse) return false;
        DadPool pool = DadPool(msg.sender);
        IERC20 b = IERC20(pool.tokenB());
        if (hook == Hook.Observe) {
            (observedA, observedB) = pool.getReserves();
            pendingOutputBalance = b.balanceOf(msg.sender);
        }
        if (hook == Hook.CollectB) pool.collectExcess(address(b));
        if (hook == Hook.CollectBQuietly) {
            (bool ok, bytes memory reason) = address(pool).call(abi.encodeCall(pool.collectExcess, (address(b))));
            require(!ok);
            callbackFailure = reason;
        }
        if (hook == Hook.DonateB) require(b.transfer(msg.sender, 1));
        return true;
    }
}

contract PoolSettlementTest is Test {
    SettlementReserve private a;
    SettlementReserve private b;
    DadPool private pool;
    address private local = makeAddr("Local recipient");

    function setUp() public {
        a = new SettlementReserve();
        b = new SettlementReserve();
        pool = DadPool(
            new DadPoolFactory()
                .createPool(
                    address(a), address(b), 100, local, keccak256("did:web:settlement.example"), "Settlement", "S"
                )
        );
        a.approve(address(pool), 20_000);
        b.approve(address(pool), 20_000);
        pool.addLiquidity(10_000, 10_000, 9_000, block.timestamp);
    }

    function _assertUnchanged() private view {
        (uint256 x, uint256 y) = pool.getReserves();
        assertEq(x, 10_000);
        assertEq(y, 10_000);
        assertEq(pool.totalSupply(), 10_000);
        assertEq(pool.balanceOf(address(this)), 9_000);
        assertEq(a.allowance(address(this), address(pool)), 10_000);
        assertEq(b.allowance(address(this), address(pool)), 10_000);
        assertEq(a.balanceOf(local), 0);
        assertEq(b.balanceOf(local), 0);
    }

    function testShortfallInAStopsSettlementUntilRestored() public {
        _checkShortfall(a, b);
    }

    function testShortfallInBStopsSettlementUntilRestored() public {
        _checkShortfall(b, a);
    }

    function _checkShortfall(SettlementReserve short, SettlementReserve surplus) private {
        surplus.transfer(address(pool), 7);
        short.shrink(address(pool));
        bytes memory failure = abi.encodeWithSelector(DadPool.InexactTransfer.selector, address(short));
        vm.expectRevert(failure);
        pool.addLiquidity(2_000, 2_000, 2_000, block.timestamp);
        vm.expectRevert(failure);
        pool.removeLiquidity(9_000, 0, 0, block.timestamp);
        vm.expectRevert(failure);
        pool.swap(address(short), 1_000, 1, block.timestamp);
        vm.expectRevert(failure);
        pool.swap(address(surplus), 1_000, 1, block.timestamp);
        vm.expectRevert(failure);
        pool.collectExcess(address(surplus));
        _assertUnchanged();
        assertEq(short.balanceOf(address(pool)), 9_999);
        assertEq(surplus.balanceOf(address(pool)), 10_007);

        short.transfer(address(pool), 1);
        assertEq(pool.collectExcess(address(surplus)), 7);
        pool.removeLiquidity(9_000, 9_000, 9_000, block.timestamp);
        assertEq(a.balanceOf(address(pool)), 1_000);
        assertEq(b.balanceOf(address(pool)), 1_000);
        assertEq(pool.totalSupply(), 1_000);
    }

    function testFeePaymentObservesFinalReservesBeforeOutputDelivery() public {
        a.watch(local, SettlementReserve.Hook.Observe);
        uint256 out = pool.swap(address(a), 1_000, 1, block.timestamp);
        assertEq(a.balanceOf(local), 5);
        assertEq(a.observedA(), 10_995);
        assertEq(a.observedB(), 10_000 - out);
        assertEq(a.pendingOutputBalance(), 10_000);
        assertEq(b.balanceOf(address(pool)), a.observedB());
        assertEq(a.balanceOf(address(pool)), a.observedA());
    }

    // The token refuses the fee because its callback was refused, so the documented fallback compounds it.
    function testFeeCallbackCannotCollectPendingSwapOutput() public {
        a.watch(local, SettlementReserve.Hook.CollectB);
        vm.expectCall(address(pool), abi.encodeCall(pool.collectExcess, (address(b))));
        uint256 out = pool.swap(address(a), 1_000, 1, block.timestamp);
        _assertOutputReachedOnlyTheTrader(out, 0);
    }

    function testFeeCallbackThatHidesItsFailureStillCollectsNothing() public {
        a.watch(local, SettlementReserve.Hook.CollectBQuietly);
        uint256 out = pool.swap(address(a), 1_000, 1, block.timestamp);
        assertEq(a.callbackFailure(), abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector));
        _assertOutputReachedOnlyTheTrader(out, 5);
    }

    function _assertOutputReachedOnlyTheTrader(uint256 out, uint256 fee) private view {
        // floor(990 * 10_000 / 10_990)
        assertEq(out, 900);
        (uint256 x, uint256 y) = pool.getReserves();
        assertEq(x, 11_000 - fee);
        assertEq(y, 9_100);
        assertEq(a.balanceOf(address(pool)), x);
        assertEq(b.balanceOf(address(pool)), y);
        assertEq(a.balanceOf(local), fee);
        assertEq(b.balanceOf(address(a)), 0);
        assertEq(b.balanceOf(address(this)), 90_900);
    }

    function testExtraBReceivedDuringFeePaymentRevertsEvenWithExistingSurplus() public {
        b.transfer(address(pool), 7);
        b.transfer(address(a), 1);
        a.watch(local, SettlementReserve.Hook.DonateB);
        vm.expectRevert(abi.encodeWithSelector(DadPool.InexactTransfer.selector, address(b)));
        pool.swap(address(a), 1_000, 1, block.timestamp);
        _assertUnchanged();
        assertEq(a.balanceOf(address(this)), 90_000);
        assertEq(b.balanceOf(address(a)), 1);
        assertEq(b.balanceOf(address(pool)), 10_007);
        assertEq(pool.collectExcess(address(b)), 7);
    }

    function testFalseOnLastTransferRestoresUserFeeAndCollectibleExcess() public {
        b.transfer(address(pool), 7);
        b.watch(address(this), SettlementReserve.Hook.ReturnFalse);
        bytes memory failure = abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(b));
        vm.expectRevert(failure);
        pool.swap(address(a), 1_000, 1, block.timestamp);
        vm.expectRevert(failure);
        pool.collectExcess(address(b));
        _assertUnchanged();
        assertEq(a.balanceOf(address(this)), 90_000);
        assertEq(b.balanceOf(address(this)), 89_993);
        assertEq(a.balanceOf(address(pool)), 10_000);
        assertEq(b.balanceOf(address(pool)), 10_007);
        vm.prank(local);
        assertEq(pool.collectExcess(address(b)), 7);
        assertEq(b.balanceOf(local), 7);
    }
}
