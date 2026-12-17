// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title Receiver
/// @notice One per route, deployed by the RouteEscrow as a minimal clone at a CREATE2 address salted with the
///         route id. Providers pay leg B here. It holds no state and moves funds only when the escrow calls it:
///         to the escrow on `collect`, or to the recipient of a RESCUE order the route signer signed.
/// @dev `escrow` is an immutable of the implementation; clones delegate to that code and read the same value.
contract Receiver {
    using SafeERC20 for IERC20;

    address public immutable escrow;

    error NotEscrow();
    error EthTransferFailed();

    constructor(address escrow_) {
        escrow = escrow_;
    }

    receive() external payable {}

    /// @notice Sends this receiver's whole balance of `token` (`address(0)` = ETH) to the escrow.
    function push(address token) external returns (uint256 amount) {
        if (msg.sender != escrow) revert NotEscrow();
        if (token == address(0)) {
            amount = address(this).balance;
            if (amount != 0) {
                (bool ok,) = escrow.call{value: amount}("");
                if (!ok) revert EthTransferFailed();
            }
        } else {
            amount = IERC20(token).balanceOf(address(this));
            if (amount != 0) IERC20(token).safeTransfer(escrow, amount);
        }
    }

    /// @notice Sends `amount` of an ERC-20 `token` held here straight to `to`. The escrow calls this only for a
    ///         signed RESCUE of a token `collect` refuses, so the escrow never takes custody of it.
    function pushTo(address token, address to, uint256 amount) external {
        if (msg.sender != escrow) revert NotEscrow();
        IERC20(token).safeTransfer(to, amount);
    }
}
