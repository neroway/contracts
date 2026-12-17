// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {BaseTest} from "../Base.t.sol";
import {MockWETH, MockV3Factory} from "../utils/MockV3.sol";
// Pulls the PoolManager artifact into a --match-path build so deployCode can find it.
import "../utils/PoolManagerArtifact.sol";

/// @notice Liquidity and swap helper owned by one actor: adds or removes any range (negative delta) and swaps
///         exact-in on a v4 pool. Pays ERC-20s from `owner` (approve this contract), ETH from msg.value, and
///         sends every positive delta and any unused ETH back to `owner`.
contract AdvLP is IUnlockCallback {
    IPoolManager public immutable pm;
    address public immutable owner;

    struct Job {
        uint8 kind; // 0 modify, 1 swap
        PoolKey key;
        int24 lo;
        int24 hi;
        int256 delta;
        bool zfo;
        uint256 amountIn;
        uint160 limit; // swap price limit; zero means the end of the range
    }

    constructor(IPoolManager pm_) {
        pm = pm_;
        owner = msg.sender;
    }

    receive() external payable {}

    function modify(PoolKey memory key, int24 lo, int24 hi, int256 delta)
        external
        payable
        returns (int128 a0, int128 a1)
    {
        require(msg.sender == owner, "owner");
        (a0, a1) = abi.decode(pm.unlock(abi.encode(Job(0, key, lo, hi, delta, false, 0, 0))), (int128, int128));
        _refund();
    }

    function swapExactIn(PoolKey memory key, bool zfo, uint256 amountIn)
        external
        payable
        returns (int128 a0, int128 a1)
    {
        require(msg.sender == owner, "owner");
        (a0, a1) = abi.decode(pm.unlock(abi.encode(Job(1, key, 0, 0, 0, zfo, amountIn, 0))), (int128, int128));
        _refund();
    }

    /// @notice Exact-in swap that stops at `limit` (a partial fill is fine): moves a pool to a chosen price.
    function swapTo(PoolKey memory key, bool zfo, uint256 amountIn, uint160 limit)
        external
        payable
        returns (int128 a0, int128 a1)
    {
        require(msg.sender == owner, "owner");
        (a0, a1) = abi.decode(pm.unlock(abi.encode(Job(1, key, 0, 0, 0, zfo, amountIn, limit))), (int128, int128));
        _refund();
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm), "pm");
        Job memory j = abi.decode(raw, (Job));
        BalanceDelta d;
        if (j.kind == 0) {
            (d,) = pm.modifyLiquidity(j.key, IPoolManager.ModifyLiquidityParams(j.lo, j.hi, j.delta, bytes32(0)), "");
        } else {
            uint160 lim = j.limit != 0 ? j.limit : (j.zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
            d = pm.swap(j.key, IPoolManager.SwapParams(j.zfo, -int256(j.amountIn), lim), "");
        }
        _settle(j.key.currency0, d.amount0());
        _settle(j.key.currency1, d.amount1());
        return abi.encode(d.amount0(), d.amount1());
    }

    function _settle(Currency c, int128 delta) internal {
        if (delta < 0) {
            uint256 amt = uint256(uint128(-delta));
            if (Currency.unwrap(c) == address(0)) {
                pm.settle{value: amt}();
            } else {
                pm.sync(c);
                IERC20(Currency.unwrap(c)).transferFrom(owner, address(pm), amt);
                pm.settle();
            }
        } else if (delta > 0) {
            pm.take(c, owner, uint256(uint128(delta)));
        }
    }

    function _refund() internal {
        uint256 b = address(this).balance;
        if (b > 0) {
            (bool ok,) = owner.call{value: b}("");
            require(ok, "refund");
        }
    }
}

/// @notice BaseTest plus a second escrow wired to the REAL StockVenue and the REAL v4 PoolManager, with one honest
///         ETH/NVDA pool (0.3 %, full range) at the oracle price: 1 ETH = 2000/180 NVDA.
abstract contract AdvVenueBase is BaseTest {
    MockWETH internal weth;
    MockV3Factory internal v3f;
    IPoolManager internal pm;
    StockVenue internal sv;
    RouteEscrow internal esc;
    AdvLP internal honestLP;
    PoolKey internal honestKey;
    uint256 internal constant HONEST_L = 1e22; // about 3,000 ETH and 33,000 NVDA, roughly 12 M USD
    uint256 internal honestUsd; // measured TVL of the honest pool at the oracle prices

    function setUp() public virtual override {
        super.setUp();
        weth = new MockWETH();
        v3f = new MockV3Factory();
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        sv = new StockVenue(address(v3f), address(pm), address(weth), address(usdg));
        esc = new RouteEscrow(address(sv), address(registry), address(usdg), address(0));

        honestKey = _k(address(nvda), 3000, 60);
        pm.initialize(honestKey, _sqrt(2000, 180));
        honestLP = new AdvLP(pm);
        nvda.mint(address(this), 1e30);
        nvda.approve(address(honestLP), type(uint256).max);
        vm.deal(address(this), 1e25);
        (int128 a0, int128 a1) = honestLP.modify{value: 1e24}(
            honestKey, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(HONEST_L)
        );
        honestUsd = _usd(uint256(uint128(-a0)), uint256(uint128(-a1)));
    }

    receive() external payable {}

    function _k(address tok, uint24 fee, int24 spacing) internal pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(address(0)), Currency.wrap(tok), fee, spacing, IHooks(address(0)));
    }

    /// @dev sqrtPriceX96 for token1-per-token0 = num/den in raw units.
    function _sqrt(uint256 num, uint256 den) internal pure returns (uint160) {
        return uint160(Math.sqrt(Math.mulDiv(num, 1 << 192, den)));
    }

    /// @dev USD value (8 decimals) of an ETH and an NVDA amount at the mock oracle prices.
    function _usd(uint256 ethAmt, uint256 nvdaAmt) internal pure returns (uint256) {
        return ethAmt * 2000e8 / 1e18 + nvdaAmt * 180e8 / 1e18;
    }
}
