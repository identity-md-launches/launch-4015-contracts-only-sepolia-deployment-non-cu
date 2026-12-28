// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";
import {MockReserveA} from "../script/MockReserves.sol";

enum Fault {
    None,
    NoReturn,
    FalseReturn,
    NoMovement,
    Tax,
    Surcharge,
    Blocked,
    ReenterAdd,
    ReenterBurn,
    ReenterSwap,
    ReenterCollect,
    MoveOtherAsset,
    Observe
}

/// @dev Only the selected direction is affected. Changing behavior lets tests exercise exits too.
contract UnusualToken is ERC20 {
    Fault private inbound;
    Fault private outbound;
    uint256 public seenSupply;
    uint256 public seenReserve;
    error Blocked();

    constructor() ERC20("Unusual", "TST") {
        _mint(msg.sender, 1_000_000 ether);
    }

    function configure(Fault onPull, Fault onPush) external {
        inbound = onPull;
        outbound = onPush;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (outbound == Fault.NoMovement) return true;
        super.transfer(to, amount);
        return _finish(outbound, msg.sender, to);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (inbound == Fault.NoMovement) return true;
        super.transferFrom(from, to, amount);
        return _finish(inbound, from, to);
    }

    function _finish(Fault fault, address from, address to) private returns (bool) {
        if (fault == Fault.NoReturn) {
            assembly ("memory-safe") {
                return(0, 0)
            }
        }
        if (fault == Fault.FalseReturn) return false;
        if (fault == Fault.Tax) _burn(to, 1);
        if (fault == Fault.Surcharge) _burn(from, 1);
        if (fault == Fault.Blocked) revert Blocked();

        DadPool pool = DadPool(msg.sender);
        if (fault == Fault.ReenterAdd) pool.addLiquidity(1, 1, 0, block.timestamp);
        if (fault == Fault.ReenterBurn) pool.removeLiquidity(1, 0, 0, block.timestamp);
        if (fault == Fault.ReenterSwap) pool.swap(address(this), 1, 0, block.timestamp);
        if (fault == Fault.ReenterCollect) pool.collectExcess(address(this));
        if (fault == Fault.MoveOtherAsset) {
            require(IERC20(pool.tokenA()).transfer(address(pool), 1));
        }
        if (fault == Fault.Observe) {
            seenSupply = pool.totalSupply();
            (, seenReserve) = pool.getReserves();
        }
        return true;
    }
}

contract TokenBehaviorTest is Test {
    DadPool private pool;
    MockReserveA private good;
    UnusualToken private odd;
    address private recipient = makeAddr("local");

    function setUp() public {
        good = new MockReserveA(address(this));
        odd = new UnusualToken();
        pool = DadPool(
            new DadPoolFactory()
                .createPool(
                    address(good), address(odd), 100, recipient, keccak256("did:web:tests.example"), "Test", "TST"
                )
        );
        good.approve(address(pool), 100 ether);
        odd.approve(address(pool), 100 ether);
    }

    function _seed() private {
        pool.addLiquidity(10 ether, 10 ether, 1, block.timestamp);
    }

    function _unchanged(uint256 reserve) private view {
        (uint256 ra, uint256 rb) = pool.getReserves();
        assertEq(pool.totalSupply(), reserve);
        assertEq(ra, reserve);
        assertEq(rb, reserve);
        assertEq(good.balanceOf(address(pool)), reserve);
        assertEq(odd.balanceOf(address(pool)), reserve);
        assertEq(odd.balanceOf(recipient), 0);
        assertEq(good.balanceOf(recipient), 0);
        assertEq(odd.allowance(address(this), address(pool)), 100 ether - reserve);
        assertEq(good.allowance(address(this), address(pool)), 100 ether - reserve);
    }

    function testEmptyReturnDataWorksWithExactDeltas() public {
        odd.configure(Fault.NoReturn, Fault.NoReturn);
        _seed();
        pool.swap(address(odd), 1 ether, 1, block.timestamp);
        pool.swap(address(good), 1 ether, 1, block.timestamp);
        assertEq(odd.balanceOf(recipient), 0.005 ether);
        pool.removeLiquidity(pool.balanceOf(address(this)), 1, 1, block.timestamp);
        assertEq(pool.totalSupply(), 1_000);
        (uint256 ra, uint256 rb) = pool.getReserves();
        assertEq(good.balanceOf(address(pool)), ra);
        assertEq(odd.balanceOf(address(pool)), rb);
    }

    function testFalseReturnAndBlockedTokenBubbleAndRollBack() public {
        bytes memory failure = abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(odd));
        odd.configure(Fault.FalseReturn, Fault.None);
        vm.expectRevert(failure);
        _seed();
        _unchanged(0);
        odd.configure(Fault.None, Fault.FalseReturn);
        _seed();
        vm.expectRevert(failure);
        pool.removeLiquidity(1 ether, 1, 1, block.timestamp);
        odd.configure(Fault.None, Fault.Blocked);
        vm.expectRevert(UnusualToken.Blocked.selector);
        pool.swap(address(odd), 1 ether, 1, block.timestamp);
        _unchanged(10 ether);
    }

    function testNoOpTaxAndSurchargeRevertOnDeposits() public {
        for (uint256 i = uint256(Fault.NoMovement); i <= uint256(Fault.Surcharge); ++i) {
            odd.configure(Fault(i), Fault.None);
            _expectDeltaError();
            _seed();
            _unchanged(0);
        }
    }

    function testNoOpTaxAndSurchargeRevertOnSwapInputOutputFeeAndExit() public {
        _seed();
        for (uint256 i = uint256(Fault.NoMovement); i <= uint256(Fault.Surcharge); ++i) {
            odd.configure(Fault(i), Fault.None);
            _expectDeltaError();
            pool.swap(address(odd), 1 ether, 1, block.timestamp);
            odd.configure(Fault.None, Fault(i));
            _expectDeltaError();
            pool.swap(address(good), 1 ether, 1, block.timestamp);
            _expectDeltaError();
            pool.swap(address(odd), 1 ether, 1, block.timestamp);
            _expectDeltaError();
            pool.removeLiquidity(1 ether, 1, 1, block.timestamp);
            _unchanged(10 ether);
        }
    }

    function _expectDeltaError() private {
        vm.expectRevert(abi.encodeWithSelector(DadPool.InexactTransfer.selector, address(odd)));
    }

    function testCrossAssetDriftDuringSecondTransferReverts() public {
        good.transfer(address(odd), 1);
        odd.configure(Fault.MoveOtherAsset, Fault.None);
        vm.expectRevert(abi.encodeWithSelector(DadPool.InexactTransfer.selector, address(good)));
        _seed();
        _unchanged(0);
        assertEq(good.balanceOf(address(odd)), 1);
    }

    function testCallbacksSeeEffectsBeforeInteraction() public {
        odd.configure(Fault.Observe, Fault.Observe);
        _seed();
        assertEq(odd.seenSupply(), 10 ether);
        assertEq(odd.seenReserve(), 10 ether);
        pool.removeLiquidity(1 ether, 1, 1, block.timestamp);
        assertEq(odd.seenSupply(), 9 ether);
        assertEq(odd.seenReserve(), 9 ether);
        uint256 out = pool.swap(address(good), 1 ether, 1, block.timestamp);
        assertEq(odd.seenReserve(), 9 ether - out);
    }

    function testReentrantEntryPointsBlockedOnEveryPath() public {
        _seed();
        for (uint256 i = uint256(Fault.ReenterAdd); i <= uint256(Fault.ReenterCollect); ++i) {
            odd.configure(Fault(i), Fault(i));
            vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
            _seed();
            vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
            pool.removeLiquidity(1 ether, 1, 1, block.timestamp);
            vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
            pool.swap(address(odd), 1 ether, 1, block.timestamp);
            vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
            pool.swap(address(good), 1 ether, 1, block.timestamp);
            _unchanged(10 ether);
        }
        odd.configure(Fault.None, Fault.None);
        odd.transfer(address(pool), 7);
        odd.configure(Fault.None, Fault.ReenterSwap);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        pool.collectExcess(address(odd));
        assertEq(odd.balanceOf(address(pool)), 10 ether + 7);
    }
}
