// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {Lock} from "v4-core/libraries/Lock.sol";

import {IStockVenue} from "./interfaces/IStockVenue.sol";
import {IWETH, IUniswapV3Factory, IUniswapV3Pool} from "./interfaces/IUniswapV3.sol";

/// @title StockVenue
/// @notice Swaps an exact amount of ETH or USDG into a stock token through the Uniswap v3 or hookless v4 pool that
///         gives the most output, and pays the output straight to the recipient. No admin; every address is
///         immutable. Holds nothing between calls. Venue code ported in part from the Darkhood v3 and v4 venues.
/// @dev Pool choice: candidates are the v3 pools at fees 100, 500, 3000 and 10000 (WETH or USDG side) and the
///      hookless v4 pools at the four standard fee and tick-spacing pairs (native ETH, WETH or USDG side). Each
///      candidate is quoted by running the exact-input swap and reverting it; the one with the highest output wins.
///      A candidate whose quote reverts, fills partially, runs out of its gas allowance or pays less than `minOut`
///      is skipped and never blocks the others. Every swap, quoted or real, carries a price limit at the marginal
///      price `minOut / amountIn`, so it cannot walk the pool past the caller's floor. A candidate whose spot price
///      is already past that limit is skipped without a quote.
///      The caller cannot choose which quotes fail: the whole swap reverts with `LockedContext` when it runs inside
///      a PoolManager unlock (every v4 quote would fail) or while a v3 candidate is locked (inside its flash or
///      swap callback), instead of skipping those candidates.
contract StockVenue is IStockVenue, IUnlockCallback {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 private constant Q96 = 0x1000000000000000000000000;
    /// @notice Gas each candidate quote may use; a pool that needs more is skipped. About twice the most a real
    ///         quote used on Robinhood Chain (136,267 gas, measured cold on the eleven fork swaps on 2026-12-12), so
    ///         an attacker's spare candidate costs every swap at most this much.
    uint256 public constant QUOTE_GAS = 300_000;
    /// @notice Largest input; keeps every signed cast and v4 int128 delta in range.
    uint256 public constant MAX_AMOUNT_IN = uint256(uint128(type(int128).max));

    IUniswapV3Factory public immutable v3Factory;
    IPoolManager public immutable poolManager;
    address public immutable weth;
    address public immutable usdg;

    /// @dev Transient: the v3 pool whose callback is expected, the token it must be paid in, and the quote flag.
    bytes32 private constant ACTIVE_POOL_SLOT = 0x3b6f9cfa2a8f3e1e0d7f3c1b7a3f2a0f5d0e9c8b7a6f5e4d3c2b1a0f9e8d7c01;
    bytes32 private constant ACTIVE_IN_SLOT = 0x3b6f9cfa2a8f3e1e0d7f3c1b7a3f2a0f5d0e9c8b7a6f5e4d3c2b1a0f9e8d7c02;
    bytes32 private constant QUOTE_SLOT = 0x3b6f9cfa2a8f3e1e0d7f3c1b7a3f2a0f5d0e9c8b7a6f5e4d3c2b1a0f9e8d7c03;

    struct Candidate {
        bool found;
        bool isV4;
        address v3Pool;
        PoolKey key;
        bool zeroForOne;
        uint128 liquidity;
        uint160 priceLimit;
        uint256 quotedOut;
    }

    struct V4Swap {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        uint160 priceLimit;
        address recipient;
        bool wrapIn; // input side is WETH: wrap msg.value before settling
        bool quote; // simulate only: revert with the result
    }

    event Swapped(address indexed tokenIn, address indexed tokenOut, address pool, bool v4, uint256 amountIn, uint256 amountOut);

    error BadTokenIn(address token);
    error BadValue();
    error ZeroAmount();
    error BadRecipient(address recipient);
    error NoPool(address tokenOut);
    error NotPool();
    error NotManager();
    error PartialFill(uint256 paid, uint256 amountIn);
    error BelowMinimum(uint256 amountOut, uint256 minOut);
    error InputMismatch();
    error AmountTooLarge();
    /// @dev The PoolManager is unlocked (`pool` zero) or the v3 pool `pool` is locked by the calling context.
    error LockedContext(address pool);
    /// @dev Carries a quote out of a reverted simulation.
    error QuoteResult(uint256 paid, uint256 got);

    constructor(address v3Factory_, address poolManager_, address weth_, address usdg_) {
        v3Factory = IUniswapV3Factory(v3Factory_);
        poolManager = IPoolManager(poolManager_);
        weth = weth_;
        usdg = usdg_;
    }

    /// @dev WETH unwraps never happen here; ETH arrives only as msg.value of `swap`.
    receive() external payable {
        revert BadValue();
    }

    // ------------------------------------------------------------------ swap

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address recipient)
        external
        payable
        returns (uint256 amountOut)
    {
        if (amountIn == 0) revert ZeroAmount();
        if (amountIn > MAX_AMOUNT_IN) revert AmountTooLarge();
        if (recipient == address(0) || recipient == address(this)) revert BadRecipient(recipient);
        if (tokenIn == address(0)) {
            if (msg.value != amountIn) revert BadValue();
        } else {
            if (tokenIn != usdg) revert BadTokenIn(tokenIn);
            if (msg.value != 0) revert BadValue();
            uint256 before = IERC20(usdg).balanceOf(address(this));
            IERC20(usdg).safeTransferFrom(msg.sender, address(this), amountIn);
            if (IERC20(usdg).balanceOf(address(this)) - before != amountIn) revert InputMismatch();
        }

        Candidate memory c = bestPool(tokenIn, tokenOut, amountIn, minOut);
        if (!c.found) revert NoPool(tokenOut);

        if (c.isV4) {
            amountOut = _swapV4(c, tokenIn, amountIn, recipient);
            emit Swapped(tokenIn, tokenOut, address(0), true, amountIn, amountOut);
        } else {
            amountOut = _swapV3(c, tokenIn, amountIn, recipient);
            emit Swapped(tokenIn, tokenOut, c.v3Pool, false, amountIn, amountOut);
        }
        if (amountOut < minOut || amountOut == 0) revert BelowMinimum(amountOut, minOut);
    }

    // ------------------------------------------------------------------ pool choice

    function v3Fees() public pure returns (uint24[4] memory) {
        return [uint24(100), 500, 3000, 10_000];
    }

    function v4Pairs() public pure returns (uint24[4] memory fees, int24[4] memory spacings) {
        fees = [uint24(100), 500, 3000, 10_000];
        spacings = [int24(1), 10, 60, 200];
    }

    /// @notice The pool `swap` would use for these inputs and the output it quoted; `found` is false when no
    ///         candidate fills `amountIn` completely with at least `minOut`. Not a view: each quote runs the swap
    ///         and reverts it. Call it with `eth_call` off chain. Reverts `LockedContext` when called inside a
    ///         PoolManager unlock or while a v3 candidate is locked.
    function bestPool(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut)
        public
        returns (Candidate memory best)
    {
        if (address(poolManager) != address(0) && poolManager.exttload(Lock.IS_UNLOCKED_SLOT) != bytes32(0)) {
            revert LockedContext(address(0));
        }
        address v3In = tokenIn == address(0) ? weth : tokenIn;
        uint24[4] memory fees = v3Fees();
        for (uint256 i; i < 4; ++i) {
            address pool = v3Factory.getPool(v3In, tokenOut, fees[i]);
            if (pool == address(0) || pool.code.length == 0) continue;
            (uint160 sqrtP,,,,,, bool unlocked) = IUniswapV3Pool(pool).slot0();
            // a pool created but never initialised reads unlocked == false: skip it before the lock check
            if (sqrtP == 0) continue;
            if (!unlocked) revert LockedContext(pool);
            uint128 liq = IUniswapV3Pool(pool).liquidity();
            if (liq == 0) continue;
            bool zfo = v3In < tokenOut;
            uint160 limit = priceLimit(zfo, amountIn, minOut);
            if (zfo ? sqrtP <= limit : sqrtP >= limit) continue;
            (bool ok, uint256 out) = _quoteV3(pool, zfo, v3In, amountIn, limit);
            if (ok && out >= minOut && out > best.quotedOut) {
                best.found = true;
                best.isV4 = false;
                best.v3Pool = pool;
                best.zeroForOne = zfo;
                best.liquidity = liq;
                best.priceLimit = limit;
                best.quotedOut = out;
            }
        }
        if (address(poolManager) == address(0)) return best;
        (uint24[4] memory v4f, int24[4] memory v4s) = v4Pairs();
        address[2] memory sides = tokenIn == address(0) ? [address(0), weth] : [tokenIn, address(0)];
        for (uint256 s; s < 2; ++s) {
            if (s == 1 && sides[1] == address(0)) break;
            address inSide = sides[s];
            for (uint256 i; i < 4; ++i) {
                PoolKey memory key = _key(inSide, tokenOut, v4f[i], v4s[i]);
                PoolId id = key.toId();
                (uint160 sqrtP,,,) = poolManager.getSlot0(id);
                uint128 liq = poolManager.getLiquidity(id);
                if (sqrtP == 0 || liq == 0) continue;
                bool zfo = inSide < tokenOut;
                uint160 limit = priceLimit(zfo, amountIn, minOut);
                if (zfo ? sqrtP <= limit : sqrtP >= limit) continue;
                (bool ok, uint256 out) = _quoteV4(key, zfo, amountIn, limit);
                if (ok && out >= minOut && out > best.quotedOut) {
                    best.found = true;
                    best.isV4 = true;
                    best.v3Pool = address(0);
                    best.key = key;
                    best.zeroForOne = zfo;
                    best.liquidity = liq;
                    best.priceLimit = limit;
                    best.quotedOut = out;
                }
            }
        }
    }

    /// @notice Square-root price limit (Q64.96) at the marginal price `minOut / amountIn` of output per input,
    ///         kept inside the valid range. With `minOut == 0` the limit is the end of the range.
    function priceLimit(bool zeroForOne, uint256 amountIn, uint256 minOut) public pure returns (uint160) {
        uint256 lo = TickMath.MIN_SQRT_PRICE + 1;
        uint256 hi = TickMath.MAX_SQRT_PRICE - 1;
        if (minOut == 0) return uint160(zeroForOne ? lo : hi);
        // zeroForOne: price (token1 per token0) falls to at least minOut / amountIn.
        // oneForZero: price rises to at most amountIn / minOut.
        (uint256 num, uint256 den) = zeroForOne ? (minOut, amountIn) : (amountIn, minOut);
        if (num / den >= (uint256(1) << 64)) return uint160(hi);
        uint256 s = Math.sqrt(Math.mulDiv(num, uint256(1) << 192, den));
        if (s < lo) s = lo;
        if (s > hi) s = hi;
        return uint160(s);
    }

    /// @notice Output of `amountIn` at the pool's spot price, before fee and price impact.
    function spotOut(uint160 sqrtP, bool zeroForOne, uint256 amountIn) public pure returns (uint256) {
        if (sqrtP == 0) return 0;
        if (zeroForOne) {
            // token1 per token0 = (sqrtP / 2^96)^2
            return Math.mulDiv(Math.mulDiv(amountIn, sqrtP, Q96), sqrtP, Q96);
        }
        return Math.mulDiv(Math.mulDiv(amountIn, Q96, sqrtP), Q96, sqrtP);
    }

    function _key(address a, address b, uint24 fee, int24 spacing) internal pure returns (PoolKey memory) {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        return PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: fee,
            tickSpacing: spacing,
            hooks: IHooks(address(0))
        });
    }

    /// @dev Reads `QuoteResult(paid, got)` out of revert data; anything else is a failed quote.
    function _decodeQuote(bytes memory reason, uint256 amountIn) internal pure returns (bool ok, uint256 got) {
        if (reason.length != 68 || bytes4(reason) != QuoteResult.selector) return (false, 0);
        uint256 paid;
        assembly ("memory-safe") {
            paid := mload(add(reason, 36))
            got := mload(add(reason, 68))
        }
        return (paid == amountIn, got);
    }

    // ------------------------------------------------------------------ v3

    function _quoteV3(address pool, bool zfo, address payToken, uint256 amountIn, uint160 limit)
        internal
        returns (bool ok, uint256 got)
    {
        _tset(ACTIVE_POOL_SLOT, uint256(uint160(pool)));
        _tset(ACTIVE_IN_SLOT, uint256(uint160(payToken)));
        _tset(QUOTE_SLOT, 1);
        try IUniswapV3Pool(pool).swap{gas: QUOTE_GAS}(address(this), zfo, int256(amountIn), limit, "") {
            ok = false; // the callback always reverts in a quote; a pool that returned did not call it
        } catch (bytes memory reason) {
            (ok, got) = _decodeQuote(reason, amountIn);
        }
        _tset(ACTIVE_POOL_SLOT, 0);
        _tset(ACTIVE_IN_SLOT, 0);
        _tset(QUOTE_SLOT, 0);
    }

    function _swapV3(Candidate memory c, address tokenIn, uint256 amountIn, address recipient)
        internal
        returns (uint256 amountOut)
    {
        address payToken = tokenIn == address(0) ? weth : tokenIn;
        if (tokenIn == address(0)) IWETH(weth).deposit{value: amountIn}();
        _tset(ACTIVE_POOL_SLOT, uint256(uint160(c.v3Pool)));
        _tset(ACTIVE_IN_SLOT, uint256(uint160(payToken)));
        (int256 a0, int256 a1) =
            IUniswapV3Pool(c.v3Pool).swap(recipient, c.zeroForOne, int256(amountIn), c.priceLimit, "");
        _tset(ACTIVE_POOL_SLOT, 0);
        _tset(ACTIVE_IN_SLOT, 0);
        int256 paid = c.zeroForOne ? a0 : a1;
        int256 got = c.zeroForOne ? a1 : a0;
        if (paid != int256(amountIn)) revert PartialFill(paid > 0 ? uint256(paid) : 0, amountIn);
        amountOut = got < 0 ? uint256(-got) : 0;
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address active = address(uint160(_tget(ACTIVE_POOL_SLOT)));
        if (active == address(0) || msg.sender != active) revert NotPool();
        if (_tget(QUOTE_SLOT) != 0) {
            uint256 paidQ = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
            int256 outQ = amount0Delta > 0 ? amount1Delta : amount0Delta;
            revert QuoteResult(paidQ, outQ < 0 ? uint256(-outQ) : 0);
        }
        address payToken = address(uint160(_tget(ACTIVE_IN_SLOT)));
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        IERC20(payToken).safeTransfer(msg.sender, owed);
    }

    // ------------------------------------------------------------------ v4

    function _quoteV4(PoolKey memory key, bool zfo, uint256 amountIn, uint160 limit)
        internal
        returns (bool ok, uint256 got)
    {
        V4Swap memory d = V4Swap({
            key: key,
            zeroForOne: zfo,
            amountIn: amountIn,
            priceLimit: limit,
            recipient: address(0),
            wrapIn: false,
            quote: true
        });
        try poolManager.unlock{gas: QUOTE_GAS}(abi.encode(d)) {
            ok = false;
        } catch (bytes memory reason) {
            (ok, got) = _decodeQuote(reason, amountIn);
        }
    }

    function _swapV4(Candidate memory c, address tokenIn, uint256 amountIn, address recipient)
        internal
        returns (uint256 amountOut)
    {
        address inSide = c.zeroForOne ? Currency.unwrap(c.key.currency0) : Currency.unwrap(c.key.currency1);
        bool wrapIn = tokenIn == address(0) && inSide == weth;
        V4Swap memory d = V4Swap({
            key: c.key,
            zeroForOne: c.zeroForOne,
            amountIn: amountIn,
            priceLimit: c.priceLimit,
            recipient: recipient,
            wrapIn: wrapIn,
            quote: false
        });
        (uint256 paid, uint256 got) = abi.decode(poolManager.unlock(abi.encode(d)), (uint256, uint256));
        if (paid != amountIn) revert PartialFill(paid, amountIn);
        amountOut = got;
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotManager();
        V4Swap memory d = abi.decode(raw, (V4Swap));
        BalanceDelta delta = poolManager.swap(
            d.key,
            IPoolManager.SwapParams({
                zeroForOne: d.zeroForOne,
                amountSpecified: -int256(d.amountIn),
                sqrtPriceLimitX96: d.priceLimit
            }),
            ""
        );
        int128 inDelta = d.zeroForOne ? delta.amount0() : delta.amount1();
        int128 outDelta = d.zeroForOne ? delta.amount1() : delta.amount0();
        uint256 paid = inDelta < 0 ? uint256(uint128(-inDelta)) : 0;
        uint256 got = outDelta > 0 ? uint256(uint128(outDelta)) : 0;
        if (d.quote) revert QuoteResult(paid, got);
        if (paid != d.amountIn) revert PartialFill(paid, d.amountIn);
        Currency inC = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency outC = d.zeroForOne ? d.key.currency1 : d.key.currency0;

        if (Currency.unwrap(inC) == address(0)) {
            poolManager.settle{value: paid}();
        } else {
            if (d.wrapIn) IWETH(weth).deposit{value: paid}();
            poolManager.sync(inC);
            IERC20(Currency.unwrap(inC)).safeTransfer(address(poolManager), paid);
            poolManager.settle();
        }
        if (got > 0) poolManager.take(outC, d.recipient, got);
        return abi.encode(paid, got);
    }

    // ------------------------------------------------------------------ transient helpers

    function _tset(bytes32 slot, uint256 v) private {
        assembly ("memory-safe") {
            tstore(slot, v)
        }
    }

    function _tget(bytes32 slot) private view returns (uint256 v) {
        assembly ("memory-safe") {
            v := tload(slot)
        }
    }
}
