// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolFixture, DadPool} from "./PoolFixture.sol";
import {PoolBounds} from "./PoolBounds.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Each handler has its own books. Both spend from the same three wallets.
contract MarketActions is PoolBounds {
    DadPool private immutable pool;
    IERC20 private immutable a;
    IERC20 private immutable b;
    address[3] private users;

    mapping(address => uint256) private shares;
    mapping(IERC20 => uint256) private backing;
    mapping(IERC20 => uint256) private excess;
    mapping(IERC20 => uint256) private paidFees;

    constructor(DadPool market, address[3] memory actors) {
        pool = market;
        a = IERC20(pool.tokenA());
        b = IERC20(pool.tokenB());
        users = actors;
        for (uint256 i; i < users.length; ++i) {
            vm.startPrank(users[i]);
            a.approve(address(pool), type(uint256).max);
            b.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(users[0]);
        assertEq(pool.addLiquidity(10_000 ether, 40_000 ether, 1, block.timestamp), 20_000 ether - 1_000);
        shares[users[0]] = 20_000 ether - 1_000;
        backing[a] = 10_000 ether;
        backing[b] = 40_000 ether;
    }

    function deposit(uint256 actor, uint256 rawA, uint256 rawB) external {
        address user = users[actor % users.length];
        uint256 supply = pool.totalSupply();
        uint256 minA = (backing[a] - 1) / supply + 1;
        uint256 minB = (backing[b] - 1) / supply + 1;
        uint256 walletA = a.balanceOf(user);
        uint256 walletB = b.balanceOf(user);
        if (walletA < minA || walletB < minB) {
            bool empty = walletA == 0 || walletB == 0;
            vm.expectRevert(empty ? DadPool.ZeroAmount.selector : DadPool.InsufficientLiquidity.selector);
            vm.prank(user);
            pool.addLiquidity(walletA, walletB, 0, block.timestamp);
            return;
        }
        uint256 maxA = bound(rawA, minA, walletA);
        uint256 maxB = bound(rawB, minB, walletB);
        (uint256 costA, uint256 costB, uint256 issue) = _checkedPreview(pool, maxA, maxB);
        vm.prank(user);
        assertEq(pool.addLiquidity(maxA, maxB, issue, block.timestamp), issue);
        assertEq(walletA - a.balanceOf(user), costA);
        assertEq(walletB - b.balanceOf(user), costB);
        shares[user] += issue;
        backing[a] += costA;
        backing[b] += costB;
    }

    function withdraw(uint256 actor, uint256 raw, bool full) external {
        address user = users[actor % users.length];
        if (shares[user] == 0) {
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            vm.prank(user);
            pool.removeLiquidity(1, 0, 0, block.timestamp);
            return;
        }
        _exit(user, full ? shares[user] : bound(raw, 1, shares[user]));
    }

    function _exit(address user, uint256 burn) private {
        uint256 supply = pool.totalSupply();
        uint256 walletA = a.balanceOf(user);
        uint256 walletB = b.balanceOf(user);
        vm.prank(user);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(burn, 0, 0, block.timestamp);
        assertGt(outA + outB, 0);
        assertEq(a.balanceOf(user), walletA + outA);
        assertEq(b.balanceOf(user), walletB + outB);
        // Each payment must be within one raw unit of the exact fractional claim, rounded down.
        assertLe(outA * supply, backing[a] * burn);
        assertGt((outA + 1) * supply, backing[a] * burn);
        assertLe(outB * supply, backing[b] * burn);
        assertGt((outB + 1) * supply, backing[b] * burn);
        shares[user] -= burn;
        backing[a] -= outA;
        backing[b] -= outB;
    }

    function delegate(uint256 actor, uint256 raw, bool unlimited) external {
        uint256 i = actor % users.length;
        address owner = users[i];
        address spender = users[(i + 1) % users.length];
        address receiver = users[(i + 2) % users.length];
        if (shares[owner] == 0) return;
        uint256 amount = bound(raw, 1, shares[owner]);
        vm.prank(owner);
        assertTrue(pool.approve(spender, unlimited ? type(uint256).max : amount));
        vm.prank(spender);
        assertTrue(pool.transferFrom(owner, receiver, amount));
        assertEq(pool.allowance(owner, spender), unlimited ? type(uint256).max : 0);
        shares[owner] -= amount;
        shares[receiver] += amount;
    }

    function trade(uint256 actor, bool aIn, uint256 raw) external {
        address user = users[actor % users.length];
        (IERC20 input, IERC20 output) = aIn ? (a, b) : (b, a);
        uint256 wallet = input.balanceOf(user);
        if (wallet == 0) return;
        uint256 amount = bound(raw, 1, wallet);
        uint256 quote = pool.quoteOut(address(input), amount);
        _assertMaximalQuote(backing[input], backing[output], amount, quote, pool.swapFeeBps());
        if (quote == 0) {
            vm.expectRevert(DadPool.Slippage.selector);
            vm.prank(user);
            pool.swap(address(input), amount, 0, block.timestamp);
            return;
        }
        uint256 walletOut = output.balanceOf(user);
        uint256 fee = amount * pool.swapFeeBps() / 20_000;
        vm.prank(user);
        assertEq(pool.swap(address(input), amount, quote, block.timestamp), quote);
        assertEq(input.balanceOf(user), wallet - amount);
        assertEq(output.balanceOf(user), walletOut + quote);
        (uint256 nextA, uint256 nextB) = pool.getReserves();
        assertGe(nextA * nextB, backing[a] * backing[b], "product fell after local payout");
        paidFees[input] += fee;
        backing[input] += amount - fee;
        backing[output] -= quote;
    }

    // Leave donations outstanding through arbitrary trades, mints, burns and other donations.
    function donate(uint256 actor, bool useA, uint256 raw) external {
        IERC20 token = useA ? a : b;
        address user = users[actor % users.length];
        uint256 wallet = token.balanceOf(user);
        if (wallet == 0) return;
        uint256 amount = bound(raw, 1, wallet);
        uint256 quote = pool.quoteOut(address(token), backing[token]);
        vm.prank(user);
        assertTrue(token.transfer(address(pool), amount));
        assertEq(pool.quoteOut(address(token), backing[token]), quote);
        excess[token] += amount;
    }

    function collect(uint256 actor, bool useA) public {
        IERC20 token = useA ? a : b;
        address user = users[actor % users.length];
        uint256 amount = excess[token];
        uint256 wallet = token.balanceOf(user);
        if (amount == 0) vm.expectRevert(DadPool.ZeroAmount.selector);
        vm.prank(user);
        uint256 received = pool.collectExcess(address(token));
        if (amount != 0) assertEq(received, amount);
        assertEq(token.balanceOf(user), wallet + amount);
        excess[token] = 0;
    }

    function checkMarket() external view {
        (uint256 x, uint256 y) = pool.getReserves();
        assertEq(x, backing[a]);
        assertEq(y, backing[b]);
        assertEq(a.balanceOf(address(pool)), x + excess[a]);
        assertEq(b.balanceOf(address(pool)), y + excess[b]);
        assertEq(a.balanceOf(pool.feeRecipient()), paidFees[a]);
        assertEq(b.balanceOf(pool.feeRecipient()), paidFees[b]);
        uint256 supply = 1_000;
        assertEq(pool.balanceOf(pool.LOCK()), supply);
        for (uint256 i; i < users.length; ++i) {
            assertEq(pool.balanceOf(users[i]), shares[users[i]]);
            supply += shares[users[i]];
        }
        assertEq(pool.totalSupply(), supply);
        assertGe(x * y, supply * supply);
    }

    function settle() external {
        for (uint256 i; i < users.length; ++i) {
            if (shares[users[i]] != 0) _exit(users[i], shares[users[i]]);
        }
        if (excess[a] != 0) collect(0, true);
        if (excess[b] != 0) collect(1, false);
        assertEq(pool.totalSupply(), 1_000);
        assertEq(a.balanceOf(address(pool)), backing[a]);
        assertEq(b.balanceOf(address(pool)), backing[b]);
    }
}

contract SharedReservesInvariantTest is PoolFixture {
    address private carol = makeAddr("Carol");
    address private secondRecipient = makeAddr("Second organization");
    bytes32 private constant OTHER_DID = keccak256("did:web:second.example");
    DadPool private other;
    MarketActions private firstMarket;
    MarketActions private secondMarket;

    function setUp() public override {
        super.setUp();
        vm.startPrank(alice);
        a.transfer(carol, 200_000 ether);
        b.transfer(carol, 200_000 ether);
        vm.stopPrank();
        vm.prank(bob);
        other = DadPool(factory.createPool(address(b), address(a), 100, secondRecipient, OTHER_DID, "Other", "ORG"));
        firstMarket = new MarketActions(pool, [alice, bob, carol]);
        secondMarket = new MarketActions(other, [bob, carol, alice]);
        _target(firstMarket);
        _target(secondMarket);
    }

    function _target(MarketActions market) private {
        bytes4[] memory actions = new bytes4[](6);
        actions[0] = market.deposit.selector;
        actions[1] = market.withdraw.selector;
        actions[2] = market.delegate.selector;
        actions[3] = market.trade.selector;
        actions[4] = market.donate.selector;
        actions[5] = market.collect.selector;
        targetSelector(FuzzSelector({addr: address(market), selectors: actions}));
        targetContract(address(market));
    }

    /// forge-config: default.invariant.runs = 256
    function invariant_IndependentClaimsFeesAndSurplus() public view {
        firstMarket.checkMarket();
        secondMarket.checkMarket();
        _checkSupply(a);
        _checkSupply(b);
        assertEq(factory.totalSupply(), 0);
        assertEq(factory.allPoolsLength(), 2);
        assertEq(factory.allPools(0), address(pool));
        assertEq(factory.allPools(1), address(other));
        assertEq(pool.dadDidHash(), DID);
        assertEq(other.dadDidHash(), OTHER_DID);
        assertEq(pool.feeRecipient(), treasury);
        assertEq(other.feeRecipient(), secondRecipient);
        assertEq(pool.swapFeeBps(), 30);
        assertEq(other.swapFeeBps(), 100);
    }

    function _checkSupply(IERC20 token) private view {
        uint256 wallets = token.balanceOf(alice) + token.balanceOf(bob) + token.balanceOf(carol);
        uint256 markets = token.balanceOf(address(pool)) + token.balanceOf(address(other));
        uint256 fees = token.balanceOf(treasury) + token.balanceOf(secondRecipient);
        assertEq(wallets + markets + fees, 1_000_000 ether);
        assertEq(token.totalSupply(), 1_000_000 ether);
        assertEq(token.balanceOf(address(factory)), 0);
    }

    function afterInvariant() public {
        firstMarket.settle();
        secondMarket.settle();
        invariant_IndependentClaimsFeesAndSurplus();
    }
}
