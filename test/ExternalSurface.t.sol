// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolFixture, DadPool, DadPoolFactory} from "./PoolFixture.sol";

// Controls: the same contracts with one privileged function whose name no deny-list would guess.
contract PoolWithRescue is DadPool {
    constructor(address a, address b, address recipient, bytes32 did) DadPool(a, b, 30, recipient, did) {}

    function rescue(address token, address to, uint256 value) external {
        require(msg.sender == factory);
        IERC20(token).transfer(to, value);
    }
}

contract FactoryWithRescue is DadPoolFactory {
    function rescue(address pool, address token, address to, uint256 value) external {
        require(msg.sender == listings[pool].creator);
        PoolWithRescue(pool).rescue(token, to, value);
    }
}

/// @notice Pins the whole external ABI of the deployed contracts, so an entry point of any name must be added
/// here, and therefore reviewed for privilege, before the suite passes again.
/// @dev Tests have no filesystem access to compiler artifacts. The selectors are read from the runtime
/// dispatcher instead, where each one is a `PUSH selector, EQ, PUSH destination, JUMPI` sequence.
contract ExternalSurfaceTest is PoolFixture {
    bytes4[] private poolSurface;
    bytes4[] private factorySurface;

    function setUp() public override {
        super.setUp();

        // State-changing. None reads a role: liquidity and allowances belong to the caller, surplus to anyone.
        _allowPool("addLiquidity(uint256,uint256,uint256,uint256)");
        _allowPool("removeLiquidity(uint256,uint256,uint256,uint256)");
        _allowPool("swap(address,uint256,uint256,uint256)");
        _allowPool("collectExcess(address)");
        _allowPool("approve(address,uint256)");
        _allowPool("transfer(address,uint256)");
        _allowPool("transferFrom(address,address,uint256)");
        // Read-only.
        _allowPool("BPS()");
        _allowPool("LOCAL_FEE_DIVISOR()");
        _allowPool("LOCAL_FEE_GAS()");
        _allowPool("LOCK()");
        _allowPool("MAX_RESERVE()");
        _allowPool("MAX_SWAP_FEE_BPS()");
        _allowPool("MINIMUM_LIQUIDITY()");
        _allowPool("allowance(address,address)");
        _allowPool("balanceOf(address)");
        _allowPool("dadDidHash()");
        _allowPool("decimals()");
        _allowPool("factory()");
        _allowPool("feeRecipient()");
        _allowPool("getReserves()");
        _allowPool("name()");
        _allowPool("previewAddLiquidity(uint256,uint256)");
        _allowPool("quoteOut(address,uint256)");
        _allowPool("swapFeeBps()");
        _allowPool("symbol()");
        _allowPool("tokenA()");
        _allowPool("tokenB()");
        _allowPool("totalSupply()");

        // State-changing, open to every caller.
        _allowFactory("createPool(address,address,uint16,address,bytes32,string,string)");
        // Read-only.
        _allowFactory("allPools(uint256)");
        _allowFactory("allPoolsLength()");
        _allowFactory("creatorPoolCount(address)");
        _allowFactory("isPool(address)");
        _allowFactory("listings(address)");
        _allowFactory("symbol()");
        _allowFactory("totalSupply()");
    }

    function testPoolExposesOnlyTheReviewedEntryPoints() public view {
        _assertSurface(address(pool).code, poolSurface);
    }

    function testFactoryExposesOnlyTheReviewedEntryPoints() public view {
        _assertSurface(address(factory).code, factorySurface);
    }

    function testAnUnguessedPrivilegedFunctionIsDetectedInThePool() public {
        PoolWithRescue altered = new PoolWithRescue(address(a), address(b), treasury, DID);
        _assertOnlyExtra(address(altered).code, poolSurface, PoolWithRescue.rescue.selector);
    }

    function testAnUnguessedPrivilegedFunctionIsDetectedInTheFactory() public {
        FactoryWithRescue altered = new FactoryWithRescue();
        _assertOnlyExtra(address(altered).code, factorySurface, FactoryWithRescue.rescue.selector);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_NoFallbackAcceptsAnyOtherCall(bytes4 selector, bytes calldata tail, bool byCreator) public {
        bytes memory data = bytes.concat(selector, tail);
        address caller = byCreator ? address(this) : address(factory);
        if (!_contains(poolSurface, selector)) _assertRefused(caller, address(pool), 0, data);
        if (!_contains(factorySurface, selector)) _assertRefused(caller, address(factory), 0, data);
    }

    function testNoReceiveOrShortCalldataEntryPoint() public {
        vm.deal(bob, 1 ether);
        address[2] memory targets = [address(pool), address(factory)];
        for (uint256 i; i < targets.length; ++i) {
            _assertRefused(bob, targets[i], 0, "");
            _assertRefused(bob, targets[i], 1, "");
            _assertRefused(bob, targets[i], 0, hex"000000");
            _assertRefused(bob, targets[i], 0, hex"00000000");
            assertEq(targets[i].balance, 0);
        }
    }

    function _allowPool(string memory signature) private {
        poolSurface.push(bytes4(keccak256(bytes(signature))));
    }

    function _allowFactory(string memory signature) private {
        factorySurface.push(bytes4(keccak256(bytes(signature))));
    }

    function _assertRefused(address caller, address target, uint256 value, bytes memory data) private {
        vm.prank(caller);
        (bool success, bytes memory result) = target.call{value: value}(data);
        assertFalse(success, "unlisted call accepted");
        assertEq(result.length, 0);
    }

    // Equality in both directions: a missing selector would mean the scan had stopped seeing the dispatcher.
    function _assertSurface(bytes memory code, bytes4[] memory allowed) private pure {
        bytes4[] memory found = _dispatched(code);
        for (uint256 i; i < found.length; ++i) {
            assertTrue(_contains(allowed, found[i]), string.concat("unreviewed selector ", vm.toString(found[i])));
        }
        for (uint256 i; i < allowed.length; ++i) {
            assertTrue(_contains(found, allowed[i]), string.concat("selector not found ", vm.toString(allowed[i])));
        }
    }

    function _assertOnlyExtra(bytes memory code, bytes4[] memory allowed, bytes4 extra) private pure {
        assertFalse(_contains(allowed, extra));
        bytes4[] memory widened = new bytes4[](allowed.length + 1);
        for (uint256 i; i < allowed.length; ++i) {
            widened[i] = allowed[i];
        }
        widened[allowed.length] = extra;
        _assertSurface(code, widened);
    }

    function _contains(bytes4[] memory list, bytes4 selector) private pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == selector) return true;
        }
        return false;
    }

    /// @dev Walks opcodes, so immediates are never read as instructions. A selector with leading zero bytes is
    /// pushed with fewer than four. One-byte constants are the compiler's own switches on 0 and 1, so only a
    /// selector with three leading zero bytes (one in 2^24) could be missed. DUP2 may sit before EQ,
    /// depending on the compiler pipeline.
    function _dispatched(bytes memory code) private pure returns (bytes4[] memory found) {
        // The factory carries the pool's creation code as data. Its selectors are not the factory's.
        bytes memory embedded = type(DadPool).creationCode;
        uint256 skipAt = _indexOf(code, embedded);
        found = new bytes4[](256);
        uint256 count;
        uint256 i;
        while (i < code.length) {
            if (i == skipAt) {
                i += embedded.length;
                continue;
            }
            uint8 op = uint8(code[i++]);
            if (op < 0x5f || op > 0x7f) continue;
            uint256 width = op - 0x5f;
            uint256 value;
            if (width >= 2 && width <= 4) {
                for (uint256 j; j < width && i + j < code.length; ++j) {
                    value = value << 8 | uint8(code[i + j]);
                }
            }
            i += width;
            if (width < 2 || width > 4 || i + 1 >= code.length) continue;
            uint256 next = code[i] == 0x81 ? i + 1 : i;
            if (!_comparesAndJumps(code, next)) continue;
            // Casting is safe: at most four bytes were read.
            // forge-lint: disable-next-line(unsafe-typecast)
            found[count++] = bytes4(uint32(value));
        }
        assembly ("memory-safe") {
            mstore(found, count)
        }
    }

    // EQ, PUSH destination, JUMPI.
    function _comparesAndJumps(bytes memory code, uint256 at) private pure returns (bool) {
        if (at + 1 >= code.length || code[at] != 0x14) return false;
        uint8 push = uint8(code[at + 1]);
        if (push < 0x60 || push > 0x63) return false;
        uint256 jump = at + 2 + push - 0x5f;
        return jump < code.length && code[jump] == 0x57;
    }

    function _indexOf(bytes memory code, bytes memory part) private pure returns (uint256) {
        bytes32 head;
        bytes32 whole = keccak256(part);
        uint256 length = part.length;
        assembly ("memory-safe") {
            head := mload(add(part, 32))
        }
        for (uint256 i; i + length <= code.length; ++i) {
            bool same;
            assembly ("memory-safe") {
                let start := add(add(code, 32), i)
                if eq(mload(start), head) { same := eq(keccak256(start, length), whole) }
            }
            if (same) return i;
        }
        return type(uint256).max;
    }
}
