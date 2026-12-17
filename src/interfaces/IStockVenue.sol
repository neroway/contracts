// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Swaps ETH or USDG into a stock token through Uniswap v3 or v4 and pays the output straight to a
///         recipient. Called only by the RouteEscrow on Robinhood Chain.
interface IStockVenue {
    /// @param tokenIn `address(0)` for ETH (sent as msg.value) or the USDG address (transferred in beforehand).
    /// @param tokenOut The stock token.
    /// @param amountIn Exact input; the whole amount must be consumed or the call reverts.
    /// @param minOut Minimum output; pools whose spot price cannot reach it are skipped.
    /// @param recipient Receives the output directly from the pool.
    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address recipient)
        external
        payable
        returns (uint256 amountOut);
}
