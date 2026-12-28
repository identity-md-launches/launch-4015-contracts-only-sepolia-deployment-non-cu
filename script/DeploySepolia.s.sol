// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";
import {MockReserveA, MockReserveB} from "./MockReserves.sol";

/// @notice Sepolia only. The operator supplies its own DID hash and desired swap fee.
/// @dev Use runWithFactory for the already launched registry. No wallet configuration is read here.
contract DeploySepolia is Script {
    uint256 private constant SEPOLIA = 11_155_111;
    uint256 private constant SEED = 10_000 ether;
    uint256 private constant TRADE = 100 ether;
    uint256 private constant WINDOW = 30 minutes;

    error SmokeCheckFailed(bytes32 check);

    struct Deployment {
        DadPoolFactory factory;
        MockReserveA a;
        MockReserveB b;
        DadPool pool;
    }

    function run(address operator, bytes32 didHash, uint16 feeBps) external returns (Deployment memory d) {
        _start(operator, didHash, feeBps);
        d.factory = new DadPoolFactory();
        _smoke(d, operator, didHash, feeBps);
    }

    function runWithFactory(DadPoolFactory factory, address operator, bytes32 didHash, uint16 feeBps)
        external
        returns (Deployment memory d)
    {
        require(address(factory).code.length != 0, "missing factory");
        _start(operator, didHash, feeBps);
        d.factory = factory;
        _smoke(d, operator, didHash, feeBps);
    }

    function _start(address operator, bytes32 didHash, uint16 feeBps) private {
        require(block.chainid == SEPOLIA, "Sepolia only");
        require(operator != address(0) && didHash != bytes32(0) && feeBps <= 100, "invalid config");
        vm.startBroadcast(operator);
    }

    function _smoke(Deployment memory d, address operator, bytes32 didHash, uint16 feeBps) private {
        d.a = new MockReserveA(operator);
        d.b = new MockReserveB(operator);
        // All smoke fees compound. There is deliberately no local recipient.
        d.pool = DadPool(
            d.factory.createPool(address(d.a), address(d.b), feeBps, address(0), didHash, "D@D Liquidity Share", "DLP")
        );
        uint256 deadline = block.timestamp + WINDOW;
        require(d.a.approve(address(d.pool), SEED + TRADE) && d.b.approve(address(d.pool), SEED), "approval");
        uint256 shares = d.pool.addLiquidity(SEED, SEED, SEED - 1_000, deadline);
        uint256 quote = d.pool.quoteOut(address(d.a), TRADE);
        d.pool.swap(address(d.a), TRADE, quote, deadline);
        d.pool.removeLiquidity(shares, (SEED + TRADE) * shares / SEED, (SEED - quote) * shares / SEED, deadline);
        vm.stopBroadcast();

        checkSmoke(d, operator, didHash, feeBps);
    }

    function _check(bool ok, bytes32 check) private pure {
        if (!ok) revert SmokeCheckFailed(check);
    }

    function _checkToken(IERC20 token, address operator, address pool, uint256 reserve) private view {
        _check(token.balanceOf(pool) == reserve, "balances");
        _check(
            token.totalSupply() == 1_000_000 ether && token.balanceOf(operator) + reserve == 1_000_000 ether, "supply"
        );
        _check(token.allowance(operator, pool) == 0, "allowances");
    }

    /// @notice Re-run against a Sepolia fork immediately after inclusion, before any other trading.
    function checkSmoke(Deployment memory d, address operator, bytes32 didHash, uint16 feeBps) public view {
        require(block.chainid == SEPOLIA, "Sepolia only");
        address pool = address(d.pool);
        (address creator,,) = d.factory.listings(pool);
        _check(creator == operator && d.pool.factory() == address(d.factory), "registration");
        _check(d.pool.tokenA() == address(d.a) && d.pool.tokenB() == address(d.b), "pair");
        _check(d.pool.dadDidHash() == didHash && d.pool.swapFeeBps() == feeBps, "configuration");
        _check(d.pool.feeRecipient() == address(0) && d.factory.totalSupply() == 0, "unexpected rent");
        _check(d.pool.totalSupply() == 1_000 && d.pool.balanceOf(d.pool.LOCK()) == 1_000, "lock");
        (uint256 a, uint256 b) = d.pool.getReserves();
        // For every allowed rate the final lock backs exactly these rounded amounts.
        _check(a == 1_010 && b == 991, "reserves");
        _checkToken(d.a, operator, pool, a);
        _checkToken(d.b, operator, pool, b);
    }
}
