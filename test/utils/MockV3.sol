// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IV3Callback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "eth");
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

contract MockV3Factory {
    mapping(bytes32 => address) internal _pools;

    function setPool(address a, address b, uint24 fee, address pool) external {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        _pools[keccak256(abi.encode(t0, t1, fee))] = pool;
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return _pools[keccak256(abi.encode(t0, t1, fee))];
    }
}

/// @notice Constant-price v3 stand-in: pays out at its spot price minus its fee from its own reserve, then
///         asks the caller to pay through the v3 callback and checks it was paid.
contract MockV3Pool {
    uint256 private constant Q96 = 0x1000000000000000000000000;
    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    uint160 public sqrtPriceX96;
    uint128 public liquidity;
    bool public partialFill;
    /// @dev Test double for a pool that pays differently than it quoted: applies only when the output goes to an
    ///      address other than the caller (the venue quotes with itself as recipient).
    bool public partialWhenPayingOthers;
    bool public shortWhenPayingOthers;

    constructor(address a, address b, uint24 fee_, uint160 sqrtP, uint128 liq) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        fee = fee_;
        sqrtPriceX96 = sqrtP;
        liquidity = liq;
    }

    function setPartial(bool p) external {
        partialFill = p;
    }

    function setDivergent(bool partial_, bool short_) external {
        partialWhenPayingOthers = partial_;
        shortWhenPayingOthers = short_;
    }

    function setState(uint160 sqrtP, uint128 liq) external {
        sqrtPriceX96 = sqrtP;
        liquidity = liq;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtPriceX96, 0, 0, 1, 1, 0, true);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 limit, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        require(amountSpecified > 0, "exact in only");
        // as a real pool: the limit must lie beyond the current price in the swap direction
        require(zeroForOne ? limit < sqrtPriceX96 : limit > sqrtPriceX96, "SPL");
        bool others = recipient != msg.sender;
        uint256 used =
            partialFill || (others && partialWhenPayingOthers) ? uint256(amountSpecified) / 2 : uint256(amountSpecified);
        uint256 out = zeroForOne
            ? Math.mulDiv(Math.mulDiv(used, sqrtPriceX96, Q96), sqrtPriceX96, Q96)
            : Math.mulDiv(Math.mulDiv(used, Q96, sqrtPriceX96), Q96, sqrtPriceX96);
        out = out * (1e6 - fee) / 1e6;
        if (others && shortWhenPayingOthers) out = out * 90 / 100;
        address tIn = zeroForOne ? token0 : token1;
        address tOut = zeroForOne ? token1 : token0;
        IERC20(tOut).transfer(recipient, out);
        uint256 before = IERC20(tIn).balanceOf(address(this));
        (amount0, amount1) = zeroForOne ? (int256(used), -int256(out)) : (-int256(out), int256(used));
        IV3Callback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IERC20(tIn).balanceOf(address(this)) >= before + used, "IIA");
    }
}
