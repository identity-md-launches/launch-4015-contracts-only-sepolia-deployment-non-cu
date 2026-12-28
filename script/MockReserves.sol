// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Fixed supplies for the Sepolia smoke script only. No mint authority.
contract MockReserveA is ERC20 {
    constructor(address recipient) ERC20("MockReserveA", "MRA") {
        _mint(recipient, 1_000_000 ether);
    }
}

contract MockReserveB is ERC20 {
    constructor(address recipient) ERC20("MockReserveB", "MRB") {
        _mint(recipient, 1_000_000 ether);
    }
}
