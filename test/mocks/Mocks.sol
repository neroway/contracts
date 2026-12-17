// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {IStockVenue} from "../../src/interfaces/IStockVenue.sol";

contract MockERC20 is ERC20 {
    uint8 internal immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// @notice A stock-token stand-in: the issuer can block an address; transfers from or to it revert.
contract BlockableToken is MockERC20 {
    mapping(address => bool) public blocked;

    error AccountBlocked(address account);

    constructor(string memory n, string memory s) MockERC20(n, s, 18) {}

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (blocked[from]) revert AccountBlocked(from);
        if (blocked[to]) revert AccountBlocked(to);
        super._update(from, to, value);
    }
}

/// @notice Burns 1% of every transfer (HT-1).
contract FeeOnTransferToken is MockERC20 {
    constructor() MockERC20("Fee Token", "FOT", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

/// @notice Returns false instead of reverting while `failing` is set (HT-2).
contract FalseReturnToken {
    string public name = "False Token";
    string public symbol = "FALSE";
    uint8 public decimals = 18;
    uint256 public totalSupply;
    bool public failing;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function setFailing(bool f) external {
        failing = f;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (failing || balanceOf[msg.sender] < amount) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function approve(address s, uint256 amount) external returns (bool) {
        allowance[msg.sender][s] = amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (failing || balanceOf[from] < amount || allowance[from][msg.sender] < amount) return false;
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice Calls an arbitrary target during every transfer while armed (HT-3). The call's result is recorded
///         and ignored, so the outer transfer goes through and the test can see whether the reentry succeeded.
contract ReentrantToken is MockERC20 {
    address public target;
    bytes public payload;
    bool public armed;
    bool public lastReentrySucceeded;
    uint256 public reentryAttempts;

    constructor() MockERC20("Hook Token", "HOOK", 18) {}

    function arm(address target_, bytes calldata payload_) external {
        target = target_;
        payload = payload_;
        armed = true;
    }

    function disarm() external {
        armed = false;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (armed && from != address(0) && to != address(0)) {
            armed = false;
            reentryAttempts++;
            (bool ok,) = target.call(payload);
            lastReentrySucceeded = ok;
            armed = true;
        }
    }
}

contract MockAggregator is IAggregatorV3 {
    uint8 public decimals;
    int256 public answer;
    uint256 public updatedAt;
    uint80 public roundId = 1;

    constructor(uint8 d, int256 a) {
        decimals = d;
        answer = a;
        updatedAt = block.timestamp;
    }

    function set(int256 a, uint256 t) external {
        answer = a;
        updatedAt = t;
        roundId++;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (roundId, answer, updatedAt, updatedAt, roundId);
    }
}

/// @notice A venue the escrow tests drive directly: it keeps the input and mints the output at a fixed rate
///         (outPerIn scaled by 1e18). Misbehaviour modes let tests prove the escrow's own checks.
contract MockStockVenue is IStockVenue {
    uint8 public constant NORMAL = 0;
    uint8 public constant SHORT = 1; // pays half the computed output and ignores minOut
    uint8 public constant TO_CALLER = 2; // pays the output to msg.sender instead of the recipient
    uint8 public constant UNDERPULL = 3; // pulls half the USDG input
    uint8 public constant REVERTS = 4;

    address public immutable usdg;
    mapping(address => uint256) public rateE18; // tokenOut per unit of tokenIn (1e18 scale), per (tokenIn) key
    uint8 public mode;

    error VenueReverted();

    constructor(address usdg_) {
        usdg = usdg_;
    }

    function setRate(address tokenIn, uint256 r) external {
        rateE18[tokenIn] = r;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address recipient)
        external
        payable
        returns (uint256 amountOut)
    {
        if (mode == REVERTS) revert VenueReverted();
        if (tokenIn != address(0)) {
            uint256 pull = mode == UNDERPULL ? amountIn / 2 : amountIn;
            IERC20(tokenIn).transferFrom(msg.sender, address(this), pull);
        } else {
            require(msg.value == amountIn, "value");
        }
        amountOut = amountIn * rateE18[tokenIn] / 1e18;
        if (mode == SHORT) {
            amountOut = amountOut / 2;
        } else {
            require(amountOut >= minOut, "min");
        }
        MockERC20(tokenOut).mint(mode == TO_CALLER ? msg.sender : recipient, amountOut);
    }
}

/// @notice Refuses ETH, to test that a failed payout reverts the whole order (RL-2).
contract EthRejecter {
    receive() external payable {
        revert("no eth");
    }
}
