// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DadPool} from "./DadPool.sol";

/// @notice Permissionless directory. Anyone may use the same pair or DID, even in the same order.
/// @dev Check the pool address against the organization's own publication before using it.
contract DadPoolFactory {
    string public constant symbol = "DPFL";
    uint256 public constant totalSupply = 0;

    struct Listing {
        address creator;
        string name;
        string symbol;
    }

    address[] public allPools;
    mapping(address pool => Listing) public listings;
    mapping(address creator => uint256) public creatorPoolCount;

    error InvalidReserve(address token);
    error MissingLabel();

    event PoolCreated(
        address indexed pool,
        bytes32 indexed dadDidHash,
        address indexed creator,
        address tokenA,
        address tokenB,
        uint16 swapFeeBps,
        address feeRecipient,
        string name,
        string symbol
    );

    function allPoolsLength() external view returns (uint256) {
        return allPools.length;
    }

    function isPool(address pool) external view returns (bool) {
        return listings[pool].creator != address(0);
    }

    /// @notice Create a standalone pool in the supplied token order.
    /// @param name Directory name. The receipt always has the name D@D Liquidity Share.
    /// @param symbol_ Directory symbol. The receipt always uses DLP.
    function createPool(
        address tokenA,
        address tokenB,
        uint16 swapFeeBps,
        address feeRecipient,
        bytes32 dadDidHash,
        string calldata name,
        string calldata symbol_
    ) external returns (address pool) {
        if (tokenA.code.length == 0) revert InvalidReserve(tokenA);
        if (tokenB.code.length == 0) revert InvalidReserve(tokenB);
        if (bytes(name).length == 0 || bytes(symbol_).length == 0) revert MissingLabel();

        // Other creators cannot change the pool address between simulation and inclusion.
        bytes32 salt = keccak256(abi.encode(msg.sender, creatorPoolCount[msg.sender]++));
        pool = address(new DadPool{salt: salt}(tokenA, tokenB, swapFeeBps, feeRecipient, dadDidHash));
        listings[pool] = Listing(msg.sender, name, symbol_);
        allPools.push(pool);
        emit PoolCreated(pool, dadDidHash, msg.sender, tokenA, tokenB, swapFeeBps, feeRecipient, name, symbol_);
    }
}
