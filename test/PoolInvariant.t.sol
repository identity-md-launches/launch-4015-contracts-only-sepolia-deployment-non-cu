// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";
import {MockReserveA, MockReserveB} from "../script/MockReserves.sol";

/// @dev Independent ledger. Use modeled balances and share supply to price the next action.
/// Every real action has to succeed, with fail_on_revert enabled in foundry.toml.
contract PoolHandler is Test {
    DadPool private immutable pool;
    IERC20 private immutable a;
    IERC20 private immutable b;
    address private immutable local;
    address[4] public users;
    uint256[4] private shares;
    uint256 private supply;
    uint256 private reserveA;
    uint256 private reserveB;
    uint256 private feesA;
    uint256 private feesB;

    constructor(DadPool market) {
        pool = market;
        a = IERC20(pool.tokenA());
        b = IERC20(pool.tokenB());
        local = pool.feeRecipient();
        for (uint256 i; i < users.length; ++i) {
            users[i] = makeAddr(string.concat("actor", vm.toString(i)));
        }
    }

    /// @dev Give full exits and full-wallet deposits significant weight alongside small trades.
    function _amount(uint256 seed, uint256 limit) private pure returns (uint256) {
        if (limit == 0 || seed % 5 == 0) return limit;
        return 1 + seed % limit;
    }

    function deposit(uint256 actor, uint256 rawA, uint256 rawB) external {
        uint256 i = actor % users.length;
        address user = users[i];
        uint256 beforeA = a.balanceOf(user);
        uint256 beforeB = b.balanceOf(user);
        uint256 maxA = _amount(rawA, beforeA);
        uint256 maxB = _amount(rawB, beforeB);
        if (maxA == 0 || maxB == 0) return;

        uint256 minted;
        uint256 payA;
        uint256 payB;
        if (supply == 0) {
            minted = Math.sqrt(maxA * maxB) - 1_000;
            supply = 1_000;
            payA = maxA;
            payB = maxB;
        } else {
            minted = Math.min(maxA * supply / reserveA, maxB * supply / reserveB);
            if (minted == 0) return;
            payA = (reserveA * minted + supply - 1) / supply;
            payB = (reserveB * minted + supply - 1) / supply;
        }

        vm.startPrank(user);
        a.approve(address(pool), payA);
        b.approve(address(pool), payB);
        uint256 received = pool.addLiquidity(maxA, maxB, minted, block.timestamp);
        vm.stopPrank();
        assertEq(received, minted);
        assertEq(beforeA - a.balanceOf(user), payA);
        assertEq(beforeB - b.balanceOf(user), payB);
        shares[i] += minted;
        supply += minted;
        reserveA += payA;
        reserveB += payB;
    }

    function withdraw(uint256 actor, uint256 raw) external {
        uint256 i = actor % users.length;
        uint256 burn = _amount(raw, shares[i]);
        if (burn == 0) return;
        address user = users[i];
        uint256 beforeA = a.balanceOf(user);
        uint256 beforeB = b.balanceOf(user);
        uint256 payA = reserveA * burn / supply;
        uint256 payB = reserveB * burn / supply;
        vm.prank(user);
        (uint256 receivedA, uint256 receivedB) = pool.removeLiquidity(burn, payA, payB, block.timestamp);
        assertEq(receivedA, payA);
        assertEq(receivedB, payB);
        assertEq(a.balanceOf(user), beforeA + payA);
        assertEq(b.balanceOf(user), beforeB + payB);
        assertGt(payA + payB, 0);
        shares[i] -= burn;
        supply -= burn;
        reserveA -= payA;
        reserveB -= payB;
    }

    function trade(uint256 actor, bool aIn, uint256 raw) external {
        address user = users[actor % users.length];
        (IERC20 input, IERC20 output) = aIn ? (a, b) : (b, a);
        uint256 beforeIn = input.balanceOf(user);
        uint256 beforeOut = output.balanceOf(user);
        uint256 amount = _amount(raw, beforeIn);
        if (amount == 0) return;
        (uint256 x, uint256 y) = aIn ? (reserveA, reserveB) : (reserveB, reserveA);
        uint256 weighted = amount * 9_963;
        // Solve for the remaining output reserve, rounding up instead of rounding the payout down.
        uint256 out = y - Math.ceilDiv(x * y * 10_000, x * 10_000 + weighted);
        assertEq(pool.quoteOut(address(input), amount), out);
        if (out == 0) return;
        vm.startPrank(user);
        input.approve(address(pool), amount);
        uint256 paid = pool.swap(address(input), amount, out, block.timestamp);
        vm.stopPrank();
        assertEq(paid, out);
        assertEq(input.balanceOf(user), beforeIn - amount);
        assertEq(output.balanceOf(user), beforeOut + out);
        _recordSwap(aIn, amount, paid);
    }

    function _recordSwap(bool aIn, uint256 amount, uint256 out) private {
        (uint256 newA, uint256 newB) = pool.getReserves();
        assertGe(newA * newB, reserveA * reserveB, "k decreased on swap");
        uint256 localFee = local == address(0) ? 0 : amount * 37 / 20_000;
        if (aIn) {
            reserveA += amount - localFee;
            reserveB -= out;
            feesA += localFee;
        } else {
            reserveA -= out;
            reserveB += amount - localFee;
            feesB += localFee;
        }
    }

    function sendShares(uint256 actor, uint256 other, uint256 raw) external {
        uint256 i = actor % users.length;
        uint256 j = other % users.length;
        uint256 amount = _amount(raw, shares[i]);
        if (i == j || amount == 0) return;
        vm.prank(users[i]);
        assertTrue(pool.transfer(users[j], amount));
        shares[i] -= amount;
        shares[j] += amount;
    }

    function directSendAndCollect(uint256 actor, bool useA, uint256 raw) external {
        uint256 i = actor % users.length;
        IERC20 token = useA ? a : b;
        uint256 amount = _amount(raw, token.balanceOf(users[i]));
        if (amount == 0) return;
        vm.prank(users[i]);
        assertTrue(token.transfer(address(pool), amount));
        vm.prank(users[(i + 1) % users.length]);
        assertEq(pool.collectExcess(address(token)), amount);
    }

    function tryAdmin(uint256 actor, bool targetFactory, bool changeFee) external {
        address registry = pool.factory();
        address target = targetFactory ? registry : address(pool);
        address[4] memory callers = [registry, users[0], msg.sender, local == address(0) ? users[1] : local];
        bytes memory data = changeFee
            ? abi.encodeWithSignature("setFeeRecipient(address)", users[2])
            : abi.encodeWithSignature("mint(address,uint256)", users[3], 1 ether);
        vm.prank(callers[actor % callers.length]);
        (bool success,) = target.call(data);
        assertFalse(success, "unexpected privileged entry point");
    }

    function checkLedger() external view {
        (uint256 ra, uint256 rb) = pool.getReserves();
        assertEq(ra, reserveA);
        assertEq(rb, reserveB);
        assertEq(a.balanceOf(address(pool)), ra);
        assertEq(b.balanceOf(address(pool)), rb);
        assertEq(a.balanceOf(local), feesA);
        assertEq(b.balanceOf(local), feesB);
        assertEq(pool.totalSupply(), supply);
        assertEq(pool.balanceOf(pool.LOCK()), 1_000);
        assertGe(ra * rb, supply * supply);
        uint256 owned = 1_000;
        uint256 claimA = ra * 1_000 / supply;
        uint256 claimB = rb * 1_000 / supply;
        uint256 cashA = ra + feesA;
        uint256 cashB = rb + feesB;
        for (uint256 i; i < users.length; ++i) {
            assertEq(pool.balanceOf(users[i]), shares[i]);
            owned += shares[i];
            claimA += ra * shares[i] / supply;
            claimB += rb * shares[i] / supply;
            cashA += a.balanceOf(users[i]);
            cashB += b.balanceOf(users[i]);
        }
        assertEq(owned, supply);
        // Five claimants including the lock. Each pro rata floor loses strictly less than one unit.
        assertLe(claimA, ra);
        assertLe(claimB, rb);
        assertLe(ra - claimA, users.length);
        assertLe(rb - claimB, users.length);
        assertEq(cashA, 1_000_000 ether);
        assertEq(cashB, 1_000_000 ether);
    }
}

abstract contract PoolInvariants is Test {
    DadPoolFactory internal factory;
    DadPool internal pool;
    PoolHandler internal handler;
    MockReserveA internal a;
    MockReserveB internal b;
    address internal recipient;
    bytes32 internal constant DID = keccak256("did:web:invariants.example");

    function _setUpMarket(address local) internal {
        recipient = local;
        a = new MockReserveA(address(this));
        b = new MockReserveB(address(this));
        factory = new DadPoolFactory();
        pool = DadPool(factory.createPool(address(a), address(b), 37, local, DID, "Garden", "GRDN"));
        handler = new PoolHandler(pool);
        for (uint256 i; i < 4; ++i) {
            address user = handler.users(i);
            a.transfer(user, 250_000 ether);
            b.transfer(user, 250_000 ether);
        }
        handler.deposit(0, 10_000 ether - 1, 25_000 ether - 1);
        handler.deposit(1, 4_000 ether - 1, 3_000 ether - 1);

        bytes4[] memory actions = new bytes4[](6);
        actions[0] = handler.deposit.selector;
        actions[1] = handler.withdraw.selector;
        actions[2] = handler.trade.selector;
        actions[3] = handler.sendShares.selector;
        actions[4] = handler.directSendAndCollect.selector;
        actions[5] = handler.tryAdmin.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
        targetContract(address(handler));
    }

    function invariant_SolventConservedAndNoProtocolRent() public view {
        handler.checkLedger();
        assertEq(factory.totalSupply(), 0);
        assertEq(pool.dadDidHash(), DID);
        assertEq(pool.feeRecipient(), recipient);
        assertEq(pool.swapFeeBps(), 37);
        assertEq(a.balanceOf(address(factory)), 0);
        assertEq(b.balanceOf(address(factory)), 0);
        assertEq(pool.balanceOf(address(factory)), 0);
    }

    /// @dev At the end of every campaign actually redeem all four positions.
    function afterInvariant() public {
        for (uint256 i; i < 4; ++i) {
            handler.withdraw(i, 0);
            assertEq(pool.balanceOf(handler.users(i)), 0);
        }
        handler.checkLedger();
        assertEq(pool.totalSupply(), pool.MINIMUM_LIQUIDITY());
        assertEq(pool.balanceOf(pool.LOCK()), pool.totalSupply());
    }
}

contract SplitFeeInvariantTest is PoolInvariants {
    function setUp() public {
        _setUpMarket(makeAddr("local recipient"));
    }
}

contract CompoundingInvariantTest is PoolInvariants {
    function setUp() public {
        _setUpMarket(address(0));
    }
}
