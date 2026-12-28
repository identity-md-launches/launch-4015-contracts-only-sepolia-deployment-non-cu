// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @notice An immutable two-asset market. DLP represents pro rata claims on this pool only.
/// @dev All quantities are raw token units. Only exact, non-rebasing reserves are supported.
contract DadPool is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_SWAP_FEE_BPS = 100;
    uint256 public constant LOCAL_FEE_DIVISOR = 2;
    uint256 public constant MINIMUM_LIQUIDITY = 1_000;
    address public constant LOCK = address(0xdead);
    uint256 public constant MAX_RESERVE = type(uint112).max;
    /// @notice Gas handed to the token for the local fee payment. A refusal within it compounds the fee.
    uint256 public constant LOCAL_FEE_GAS = 300_000;
    /// @dev EIP-150 keeps 1/64 of the remaining gas, so the allowance needs 64/63 of itself plus call overhead.
    uint256 private constant LOCAL_FEE_GAS_FLOOR = LOCAL_FEE_GAS * 64 / 63 + 5_000;

    address public immutable factory;
    address public immutable tokenA;
    address public immutable tokenB;
    uint16 public immutable swapFeeBps;
    address public immutable feeRecipient;
    bytes32 public immutable dadDidHash;

    uint112 private _reserveA;
    uint112 private _reserveB;

    error InvalidPair();
    error InvalidFeeRecipient();
    error FeeTooHigh();
    error MissingDid();
    error UnknownToken();
    error Expired();
    error ZeroAmount();
    error InsufficientLiquidity();
    error Slippage();
    error ReserveLimit();
    error InexactTransfer(address token);
    error InvalidShareTransfer();
    error InvariantViolation();
    error InsufficientGas();

    event Sync(uint256 reserveA, uint256 reserveB);
    event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event Swap(
        address indexed trader, address indexed tokenIn, uint256 amountIn, uint256 amountOut, uint256 recipientFee
    );
    event ExcessCollected(address indexed collector, address indexed token, uint256 amount);

    constructor(address a, address b, uint16 feeBps, address recipient, bytes32 didHash)
        ERC20("D@D Liquidity Share", "DLP")
    {
        if (a == address(0) || b == address(0) || a == b || a == address(this) || b == address(this)) {
            revert InvalidPair();
        }
        if (feeBps > MAX_SWAP_FEE_BPS) revert FeeTooHigh();
        if (
            recipient != address(0)
                && (recipient == address(this) || recipient == msg.sender || recipient == a || recipient == b)
        ) {
            revert InvalidFeeRecipient();
        }
        if (didHash == bytes32(0)) revert MissingDid();

        factory = msg.sender;
        tokenA = a;
        tokenB = b;
        swapFeeBps = feeBps;
        feeRecipient = recipient;
        dadDidHash = didHash;
    }

    function getReserves() public view returns (uint256 reserveA, uint256 reserveB) {
        return (_reserveA, _reserveB);
    }

    /// @notice Maximum inputs are budgets. Only the amounts backing the minted shares are pulled.
    function previewAddLiquidity(uint256 maxA, uint256 maxB)
        public
        view
        returns (uint256 amountA, uint256 amountB, uint256 shares)
    {
        if (maxA == 0 || maxB == 0) revert ZeroAmount();
        if (maxA > MAX_RESERVE || maxB > MAX_RESERVE) revert ReserveLimit();
        uint256 supply = totalSupply();
        if (supply == 0) {
            uint256 root = Math.sqrt(maxA * maxB);
            if (root <= MINIMUM_LIQUIDITY) revert InsufficientLiquidity();
            return (maxA, maxB, root - MINIMUM_LIQUIDITY);
        }

        // Supply never exceeds sqrt(k). Round shares down, then each required deposit up.
        (uint256 a, uint256 b) = getReserves();
        shares = Math.min(maxA * supply / a, maxB * supply / b);
        if (shares == 0) revert InsufficientLiquidity();
        amountA = Math.ceilDiv(shares * a, supply);
        amountB = Math.ceilDiv(shares * b, supply);
        if (a + amountA > MAX_RESERVE || b + amountB > MAX_RESERVE) revert ReserveLimit();
    }

    function addLiquidity(uint256 maxA, uint256 maxB, uint256 minShares, uint256 deadline)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (block.timestamp > deadline) revert Expired();
        (uint256 amountA, uint256 amountB, uint256 minted) = previewAddLiquidity(maxA, maxB);
        if (minted < minShares) revert Slippage();
        (uint256 excessA, uint256 excessB) = _excess();

        _setReserves(_reserveA + amountA, _reserveB + amountB);
        if (totalSupply() == 0) _mint(LOCK, MINIMUM_LIQUIDITY);
        _mint(msg.sender, minted);
        emit LiquidityAdded(msg.sender, amountA, amountB, minted);

        _pull(IERC20(tokenA), amountA);
        _pull(IERC20(tokenB), amountB);
        _checkBacking(excessA, excessB);
        return minted;
    }

    /// @notice Burn the caller's shares. In a very skewed pool one leg may round to zero.
    /// @dev The pool must be debited exactly what it owes. The caller's own balance only has to gain the
    /// stated minimum, so a reserve that starts charging on delivery cannot lock holders into the pool.
    function removeLiquidity(uint256 shares, uint256 minA, uint256 minB, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amountA, uint256 amountB)
    {
        if (block.timestamp > deadline) revert Expired();
        if (shares == 0) revert ZeroAmount();
        if (shares > balanceOf(msg.sender)) revert InsufficientLiquidity();

        (uint256 a, uint256 b) = getReserves();
        uint256 supply = totalSupply();
        amountA = a * shares / supply;
        amountB = b * shares / supply;
        if (amountA < minA || amountB < minB) revert Slippage();
        (uint256 excessA, uint256 excessB) = _excess();

        _burn(msg.sender, shares);
        _setReserves(a - amountA, b - amountB);
        emit LiquidityRemoved(msg.sender, amountA, amountB, shares);

        if (amountA != 0) _redeem(IERC20(tokenA), amountA, minA);
        if (amountB != 0) _redeem(IERC20(tokenB), amountB, minB);
        _checkBacking(excessA, excessB);
    }

    /// @notice Full-precision exact-input price, rounded down once at the output.
    function quoteOut(address tokenIn, uint256 amountIn) public view returns (uint256 amountOut) {
        if (tokenIn != tokenA && tokenIn != tokenB) revert UnknownToken();
        if (amountIn == 0) revert ZeroAmount();
        (uint256 x, uint256 y) = tokenIn == tokenA ? (_reserveA, _reserveB) : (_reserveB, _reserveA);
        if (x == 0 || y == 0) revert InsufficientLiquidity();
        if (amountIn > MAX_RESERVE - x) revert ReserveLimit();

        // The largest numerator uses at most 112 + 14 + 112 bits.
        uint256 effective = amountIn * (BPS - swapFeeBps);
        return effective * y / (x * BPS + effective);
    }

    /// @notice Without a recipient all fees compound. Otherwise half, rounded down, is paid in tokenIn.
    /// @dev A local payment the token refuses stays in the tokenIn reserve, so it cannot stop trading.
    function swap(address tokenIn, uint256 amountIn, uint256 minOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        if (block.timestamp > deadline) revert Expired();
        amountOut = quoteOut(tokenIn, amountIn);
        if (amountOut == 0 || amountOut < minOut) revert Slippage();
        uint256 recipientFee = feeRecipient == address(0) ? 0 : amountIn * swapFeeBps / (LOCAL_FEE_DIVISOR * BPS);
        bool aIn = tokenIn == tokenA;
        (uint256 excessA, uint256 excessB) = _excess();

        _applySwap(aIn, amountIn - recipientFee, amountOut);

        _pull(IERC20(tokenIn), amountIn);
        if (recipientFee != 0 && !_payLocalFee(IERC20(tokenIn), recipientFee)) {
            // The refused share is already held by the pool. Recording it only raises the reserve and k.
            (uint256 a, uint256 b) = getReserves();
            _setReserves(aIn ? a + recipientFee : a, aIn ? b : b + recipientFee);
            recipientFee = 0;
        }
        emit Swap(msg.sender, tokenIn, amountIn, amountOut, recipientFee);
        _push(IERC20(aIn ? tokenB : tokenA), msg.sender, amountOut);
        _checkBacking(excessA, excessB);
    }

    /// @notice Direct sends buy no shares. Anyone can collect only unaccounted reserve tokens.
    function collectExcess(address token) external nonReentrant returns (uint256 amount) {
        if (token != tokenA && token != tokenB) revert UnknownToken();
        (uint256 excessA, uint256 excessB) = _excess();
        amount = token == tokenA ? excessA : excessB;
        if (amount == 0) revert ZeroAmount();
        emit ExcessCollected(msg.sender, token, amount);
        _push(IERC20(token), msg.sender, amount);
        _checkBacking(token == tokenA ? 0 : excessA, token == tokenB ? 0 : excessB);
    }

    function _applySwap(bool aIn, uint256 netIn, uint256 amountOut) private {
        (uint256 a, uint256 b) = getReserves();
        uint256 newA = aIn ? a + netIn : a - amountOut;
        uint256 newB = aIn ? b - amountOut : b + netIn;
        if (newA * newB < a * b) revert InvariantViolation();
        _setReserves(newA, newB);
    }

    function _setReserves(uint256 a, uint256 b) private {
        _reserveA = SafeCast.toUint112(a);
        _reserveB = SafeCast.toUint112(b);
        emit Sync(a, b);
    }

    function _pull(IERC20 token, uint256 amount) private {
        uint256 beforePool = token.balanceOf(address(this));
        uint256 beforeUser = token.balanceOf(msg.sender);
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != beforePool + amount || token.balanceOf(msg.sender) + amount != beforeUser)
        {
            revert InexactTransfer(address(token));
        }
    }

    function _push(IERC20 token, address to, uint256 amount) private {
        uint256 beforePool = token.balanceOf(address(this));
        uint256 beforeUser = token.balanceOf(to);
        token.safeTransfer(to, amount);
        if (token.balanceOf(address(this)) + amount != beforePool || token.balanceOf(to) != beforeUser + amount) {
            revert InexactTransfer(address(token));
        }
    }

    /// @dev Exit leg. Only the pool-side debit protects the accounting, so only that must be exact.
    function _redeem(IERC20 token, uint256 amount, uint256 minReceived) private {
        uint256 beforePool = token.balanceOf(address(this));
        uint256 beforeUser = token.balanceOf(msg.sender);
        token.safeTransfer(msg.sender, amount);
        if (token.balanceOf(address(this)) + amount != beforePool) revert InexactTransfer(address(token));
        if (token.balanceOf(msg.sender) < beforeUser + minReceived) revert Slippage();
    }

    /// @dev Returns true when the pool was debited exactly `amount`, false when the token moved nothing.
    /// The token always gets the full fixed allowance, so the gas a trader sends cannot decide the outcome:
    /// a call too short to forward it reverts instead of skipping the payment.
    function _payLocalFee(IERC20 token, uint256 amount) private returns (bool paid) {
        uint256 beforePool = token.balanceOf(address(this));
        if (gasleft() < LOCAL_FEE_GAS_FLOOR) revert InsufficientGas();
        (bool ok,) = address(token).call{gas: LOCAL_FEE_GAS}(abi.encodeCall(IERC20.transfer, (feeRecipient, amount)));
        uint256 afterPool = token.balanceOf(address(this));
        if (ok && afterPool + amount == beforePool) return true;
        if (afterPool == beforePool) return false;
        revert InexactTransfer(address(token));
    }

    function _excess() private view returns (uint256 a, uint256 b) {
        uint256 balA = IERC20(tokenA).balanceOf(address(this));
        uint256 balB = IERC20(tokenB).balanceOf(address(this));
        if (balA < _reserveA) revert InexactTransfer(tokenA);
        if (balB < _reserveB) revert InexactTransfer(tokenB);
        return (balA - _reserveA, balB - _reserveB);
    }

    // Detect a second token moving during callbacks, even when each individual transfer looks exact.
    function _checkBacking(uint256 excessA, uint256 excessB) private view {
        (uint256 a, uint256 b) = _excess();
        if (a != excessA) revert InexactTransfer(tokenA);
        if (b != excessB) revert InexactTransfer(tokenB);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == LOCK || (to == LOCK && from != address(0)) || to == address(this) || to == factory) {
            revert InvalidShareTransfer();
        }
        super._update(from, to, value);
    }
}
