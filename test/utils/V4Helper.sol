// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

/// @notice Adds full-range liquidity to a v4 pool for tests. Pays ERC-20s from `payer` (approve this helper)
///         and ETH from the value sent with `addFullRange`.
contract V4Helper is IUnlockCallback {
    IPoolManager public immutable pm;

    struct Job {
        PoolKey key;
        int24 lower;
        int24 upper;
        int256 liquidity;
        address payer;
    }

    constructor(IPoolManager pm_) {
        pm = pm_;
    }

    receive() external payable {}

    struct SwapJob {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        address payer;
    }

    function addFullRange(PoolKey memory key, uint256 liquidity) external payable {
        int24 lo = TickMath.minUsableTick(key.tickSpacing);
        int24 hi = TickMath.maxUsableTick(key.tickSpacing);
        pm.unlock(abi.encode(uint8(0), abi.encode(Job(key, lo, hi, int256(liquidity), msg.sender))));
    }

    function addRange(PoolKey memory key, int24 lo, int24 hi, uint256 liquidity) external payable {
        pm.unlock(abi.encode(uint8(0), abi.encode(Job(key, lo, hi, int256(liquidity), msg.sender))));
    }

    /// @notice Exact-input swap paid from the value sent (ETH side) or from `msg.sender` (ERC-20 side).
    function swapExactIn(PoolKey memory key, bool zeroForOne, uint256 amountIn) external payable {
        pm.unlock(abi.encode(uint8(1), abi.encode(SwapJob(key, zeroForOne, amountIn, msg.sender))));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm), "pm");
        (uint8 kind, bytes memory inner) = abi.decode(raw, (uint8, bytes));
        if (kind == 1) {
            SwapJob memory sj = abi.decode(inner, (SwapJob));
            uint160 limit = sj.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
            BalanceDelta sd = pm.swap(
                sj.key, IPoolManager.SwapParams(sj.zeroForOne, -int256(sj.amountIn), limit), ""
            );
            _settle(sj.key.currency0, sd.amount0(), sj.payer);
            _settle(sj.key.currency1, sd.amount1(), sj.payer);
            return "";
        }
        Job memory j = abi.decode(inner, (Job));
        (BalanceDelta d,) = pm.modifyLiquidity(
            j.key, IPoolManager.ModifyLiquidityParams(j.lower, j.upper, j.liquidity, bytes32(0)), ""
        );
        _settle(j.key.currency0, d.amount0(), j.payer);
        _settle(j.key.currency1, d.amount1(), j.payer);
        return "";
    }

    function _settle(Currency c, int128 delta, address payer) internal {
        if (delta < 0) {
            uint256 amt = uint256(uint128(-delta));
            if (Currency.unwrap(c) == address(0)) {
                pm.settle{value: amt}();
            } else {
                pm.sync(c);
                IERC20(Currency.unwrap(c)).transferFrom(payer, address(pm), amt);
                pm.settle();
            }
        } else if (delta > 0) {
            pm.take(c, payer, uint256(uint128(delta)));
        }
    }

    /// @notice sqrt(num / den) in Q64.96, for a price of token1 per token0 in raw units.
    function sqrtPriceX96(uint256 num, uint256 den) public pure returns (uint160) {
        return uint160(Math.sqrt(Math.mulDiv(num, 1 << 192, den)));
    }
}
