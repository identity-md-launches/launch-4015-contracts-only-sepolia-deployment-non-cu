// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";

/// @dev Plain until told otherwise. Each switch models a third-party token changing after deposits.
contract ShiftingToken is ERC20 {
    bool public taxed;
    mapping(address => bool) public blocked;
    address public watched;
    uint256 public burn;
    uint256 public seenGas;

    constructor() ERC20("Shifting", "SHF") {
        _mint(msg.sender, 1_000_000 ether);
    }

    /// @dev Takes 1% from the amount delivered. The sender is debited exactly `value`.
    function setTaxed(bool on) external {
        taxed = on;
    }

    function setBlocked(address who, bool on) external {
        blocked[who] = on;
    }

    /// @dev Transfers to `who` record the gas they were given and then burn `gasToBurn` of it.
    function watch(address who, uint256 gasToBurn) external {
        watched = who;
        burn = gasToBurn;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (to == watched) {
            uint256 start = gasleft();
            seenGas = start;
            uint256 spins;
            while (start - gasleft() < burn) ++spins;
        }
        return super.transfer(to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blocked[from] && !blocked[to], "blocked");
        super._update(from, to, value);
        if (taxed && from != address(0) && to != address(0)) super._update(to, address(0), value / 100);
    }
}

contract ResilienceTest is Test {
    DadPoolFactory private factory;
    DadPool private pool;
    ShiftingToken private plain;
    ShiftingToken private odd;
    address private local = makeAddr("local recipient");
    address private bob = makeAddr("bob");
    bytes32 private constant DID = keccak256("did:web:resilience.example");
    uint256 private constant FEE = 0.005 ether;

    function setUp() public {
        factory = new DadPoolFactory();
        plain = new ShiftingToken();
        odd = new ShiftingToken();
        pool = _create(100, local);
    }

    function _create(uint16 fee, address recipient) private returns (DadPool created) {
        created = DadPool(factory.createPool(address(plain), address(odd), fee, recipient, DID, "Resilience", "RSL"));
        plain.approve(address(created), type(uint256).max);
        odd.approve(address(created), type(uint256).max);
    }

    function _backed() private view returns (uint256 ra, uint256 rb) {
        (ra, rb) = pool.getReserves();
        assertEq(plain.balanceOf(address(pool)), ra, "plain reserve backed");
        assertEq(odd.balanceOf(address(pool)), rb, "odd reserve backed");
    }

    function _seedTwoHolders() private {
        pool.addLiquidity(10 ether, 10 ether, 1, block.timestamp);
        plain.transfer(bob, 10 ether);
        odd.transfer(bob, 10 ether);
        vm.startPrank(bob);
        plain.approve(address(pool), 10 ether);
        odd.approve(address(pool), 10 ether);
        pool.addLiquidity(10 ether, 10 ether, 1, block.timestamp);
        vm.stopPrank();
    }

    // --- a reserve that starts charging on delivery ---

    function testEveryHolderExitsBothReservesAfterTokenStartsTaxingDeliveries() public {
        _seedTwoHolders();
        odd.setTaxed(true);
        bytes memory inexact = abi.encodeWithSelector(DadPool.InexactTransfer.selector, address(odd));

        // Deposits and trades of the taxed token are still rejected by the received-delta checks.
        vm.expectRevert(inexact);
        pool.swap(address(odd), 1 ether, 1, block.timestamp);
        vm.expectRevert(inexact);
        pool.swap(address(plain), 1 ether, 1, block.timestamp);
        vm.expectRevert(inexact);
        pool.addLiquidity(1 ether, 1 ether, 1, block.timestamp);

        uint256 shares = pool.balanceOf(address(this));
        assertEq(shares, 10 ether - 1_000);
        // A holder who insists on the untaxed amount is told, and loses nothing.
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(shares, shares, shares, block.timestamp);

        uint256 plainBefore = plain.balanceOf(address(this));
        uint256 oddBefore = odd.balanceOf(address(this));
        (uint256 outPlain, uint256 outOdd) =
            pool.removeLiquidity(shares, shares, shares - shares / 100, block.timestamp);
        assertEq(outPlain, shares);
        assertEq(outOdd, shares);
        assertEq(plain.balanceOf(address(this)), plainBefore + shares, "untaxed reserve paid in full");
        assertEq(odd.balanceOf(address(this)), oddBefore + shares - shares / 100, "holder bears the token's fee");
        (uint256 ra, uint256 rb) = _backed();
        assertEq(ra, 10 ether + 1_000);
        assertEq(rb, 10 ether + 1_000);

        vm.prank(bob);
        pool.removeLiquidity(10 ether, 0, 0, block.timestamp);
        assertEq(plain.balanceOf(bob), 10 ether);
        assertEq(odd.balanceOf(bob), 10 ether - 0.1 ether);
        (ra, rb) = _backed();
        assertEq(ra, 1_000);
        assertEq(rb, 1_000);
        assertEq(pool.totalSupply(), 1_000);
    }

    function testFuzzPartialExitsStayBackedAfterTaxSwitch(uint256 first, uint256 second, bool taxPlainToo) public {
        _seedTwoHolders();
        odd.setTaxed(true);
        plain.setTaxed(taxPlainToo);
        first = bound(first, 1, pool.balanceOf(address(this)));
        second = bound(second, 1, 10 ether);

        (uint256 ra, uint256 rb) = pool.getReserves();
        (uint256 outA, uint256 outB) = pool.removeLiquidity(first, 0, 0, block.timestamp);
        (uint256 nextA, uint256 nextB) = _backed();
        assertEq(nextA, ra - outA);
        assertEq(nextB, rb - outB);

        vm.prank(bob);
        (outA, outB) = pool.removeLiquidity(second, 0, 0, block.timestamp);
        assertEq(plain.balanceOf(bob), taxPlainToo ? outA - outA / 100 : outA);
        assertEq(odd.balanceOf(bob), outB - outB / 100);
        (ra, rb) = _backed();
        assertEq(ra, nextA - outA);
        assertEq(rb, nextB - outB);
    }

    // --- a local recipient the input token refuses ---

    function testRefusedLocalFeeCompoundsAndTradingContinuesBothWays() public {
        pool.addLiquidity(100 ether, 100 ether, 1, block.timestamp);
        pool.swap(address(odd), 1 ether, 1, block.timestamp);
        assertEq(odd.balanceOf(local), FEE);

        odd.setBlocked(local, true);
        (uint256 ra, uint256 rb) = pool.getReserves();
        uint256 quote = pool.quoteOut(address(odd), 1 ether);
        vm.expectEmit(true, true, false, true, address(pool));
        emit DadPool.Sync(ra - quote, rb + 1 ether);
        vm.expectEmit(true, true, false, true, address(pool));
        emit DadPool.Swap(address(this), address(odd), 1 ether, quote, 0);
        assertEq(pool.swap(address(odd), 1 ether, quote, block.timestamp), quote, "trader gets the quoted output");

        (uint256 nextA, uint256 nextB) = _backed();
        assertEq(nextA, ra - quote);
        assertEq(nextB, rb + 1 ether, "the whole input stays in the reserve");
        assertGt(nextA * nextB, (ra - quote) * (rb + 1 ether - FEE), "LPs keep the refused share");
        assertEq(odd.balanceOf(local), FEE);

        // The smallest fee-bearing trade, the opposite direction and exits all keep working.
        pool.swap(address(odd), 200, 0, block.timestamp);
        pool.swap(address(plain), 1 ether, 1, block.timestamp);
        assertEq(plain.balanceOf(local), FEE);
        _backed();

        odd.setBlocked(local, false);
        pool.swap(address(odd), 1 ether, 1, block.timestamp);
        assertEq(odd.balanceOf(local), 2 * FEE, "payments resume when the token allows them");
        pool.removeLiquidity(pool.balanceOf(address(this)), 1, 1, block.timestamp);
        _backed();
        assertEq(pool.totalSupply(), 1_000);
    }

    function testFuzzRefusedFeeNeverLowersProduct(uint256 amountIn, bool oddIn) public {
        pool.addLiquidity(100 ether, 50 ether, 1, block.timestamp);
        odd.setBlocked(local, true);
        plain.setBlocked(local, true);
        amountIn = bound(amountIn, 1_000, 1_000 ether);
        (uint256 ra, uint256 rb) = pool.getReserves();
        address tokenIn = oddIn ? address(odd) : address(plain);
        uint256 out = pool.swap(tokenIn, amountIn, 1, block.timestamp);
        (uint256 nextA, uint256 nextB) = _backed();
        assertEq(nextA, oddIn ? ra - out : ra + amountIn);
        assertEq(nextB, oddIn ? rb + amountIn : rb - out);
        assertGe(nextA * nextB, ra * rb);
        assertEq(plain.balanceOf(local) + odd.balanceOf(local), 0);
    }

    // --- gas: a short call reverts, it never skips the payment ---

    function _sweep(uint256 gasToBurn) private returns (uint256 paid, uint256 reverted, uint256 short) {
        pool.addLiquidity(100 ether, 100 ether, 1, block.timestamp);
        odd.watch(local, gasToBurn);
        uint256 allowance = pool.LOCAL_FEE_GAS();
        for (uint256 limit = 40_000; limit <= 700_000; limit += 3_000) {
            uint256 id = vm.snapshotState();
            try pool.swap{gas: limit}(address(odd), 1 ether, 1, block.timestamp) {
                assertEq(odd.balanceOf(local), FEE, "a swap that passed must have paid the local share");
                assertLe(odd.seenGas(), allowance);
                assertGt(odd.seenGas(), allowance - 5_000, "the token got the whole allowance");
                ++paid;
            } catch (bytes memory reason) {
                assertEq(odd.balanceOf(local), 0);
                if (bytes4(reason) == DadPool.InsufficientGas.selector) ++short;
                ++reverted;
            }
            vm.revertToState(id);
        }
    }

    function testGasShortSwapRevertsInsteadOfSkippingLocalFee() public {
        (uint256 paid, uint256 reverted, uint256 short) = _sweep(0);
        assertGt(paid, 0);
        assertGt(reverted, 0);
        assertGt(short, 0);
    }

    function testGasShortSwapRevertsEvenWhenTransferIsExpensive() public {
        (uint256 paid, uint256 reverted, uint256 short) = _sweep(200_000);
        assertGt(paid, 0);
        assertGt(reverted, 0);
        assertGt(short, 0);
    }

    function testTransferExhaustingItsAllowanceCompoundsAtBoundedCost() public {
        pool.addLiquidity(100 ether, 100 ether, 1, block.timestamp);
        odd.watch(local, type(uint256).max);
        (uint256 ra, uint256 rb) = pool.getReserves();
        uint256 gasBefore = gasleft();
        uint256 out = pool.swap(address(odd), 1 ether, 1, block.timestamp);
        assertLt(gasBefore - gasleft(), pool.LOCAL_FEE_GAS() + 150_000);
        (uint256 nextA, uint256 nextB) = _backed();
        assertEq(nextA, ra - out);
        assertEq(nextB, rb + 1 ether);
        assertEq(odd.balanceOf(local), 0);
    }

    // --- rounding of the local share ---

    function testLocalShareRoundsDownToZeroBelowThreshold() public {
        pool = _create(1, local);
        pool.addLiquidity(1e9, 1e9, 1, block.timestamp);
        (uint256 ra, uint256 rb) = pool.getReserves();
        for (uint256 i; i < 10; ++i) {
            pool.swap(address(odd), 19_999, 1, block.timestamp);
        }
        assertEq(odd.balanceOf(local), 0, "below 20000 / swapFeeBps raw units the share is zero");
        (uint256 nextA, uint256 nextB) = _backed();
        assertEq(nextB, rb + 10 * 19_999, "what was truncated stays with LPs");
        assertGt(nextA * nextB, ra * rb);
        pool.swap(address(odd), 20_000, 1, block.timestamp);
        assertEq(odd.balanceOf(local), 1);
        pool.swap(address(odd), 1_999_900, 1, block.timestamp);
        assertEq(odd.balanceOf(local), 100);
        _backed();
    }
}
