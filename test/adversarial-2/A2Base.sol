// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {WETH} from "solmate/src/tokens/WETH.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {FeedRegistry} from "../../src/FeedRegistry.sol";

contract A2Token is ERC20 {
    constructor(string memory n, uint8 d) ERC20(n, n, d) {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

contract A2Feed {
    uint8 public decimals = 8;
    int256 public answer;
    uint256 public updatedAt;

    constructor(int256 a) {
        answer = a;
        updatedAt = block.timestamp;
    }

    function set(int256 a, uint256 t) external {
        answer = a;
        updatedAt = t;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

contract A2NoV3Factory {
    function getPool(address, address, uint24) external pure returns (address) {
        return address(0);
    }
}

/// @notice Minimal v4 router for LP and swaps in tests: pays negative deltas, takes positive ones to itself.
contract A2V4Helper is IUnlockCallback {
    IPoolManager public immutable pm;

    struct Call {
        bool isSwap;
        PoolKey key;
        int24 lo;
        int24 hi;
        int256 liq;
        bool zfo;
        int256 amt;
    }

    constructor(IPoolManager p) {
        pm = p;
    }

    receive() external payable {}

    function liquidity(PoolKey memory key, int24 lo, int24 hi, int256 liq) public returns (BalanceDelta d) {
        d = abi.decode(pm.unlock(abi.encode(Call(false, key, lo, hi, liq, false, 0))), (BalanceDelta));
    }

    function swapExactIn(PoolKey memory key, bool zfo, uint256 amountIn) public returns (BalanceDelta d) {
        d = abi.decode(pm.unlock(abi.encode(Call(true, key, 0, 0, 0, zfo, -int256(amountIn)))), (BalanceDelta));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm), "pm");
        Call memory c = abi.decode(raw, (Call));
        BalanceDelta d;
        if (c.isSwap) {
            uint160 lim = c.zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
            d = pm.swap(c.key, IPoolManager.SwapParams(c.zfo, c.amt, lim), "");
        } else {
            (d,) = pm.modifyLiquidity(c.key, IPoolManager.ModifyLiquidityParams(c.lo, c.hi, c.liq, bytes32(0)), "");
        }
        _settle(c.key.currency0, d.amount0());
        _settle(c.key.currency1, d.amount1());
        return abi.encode(d);
    }

    function _settle(Currency cur, int128 a) internal {
        if (a < 0) {
            uint256 owe = uint256(uint128(-a));
            if (Currency.unwrap(cur) == address(0)) {
                pm.settle{value: owe}();
            } else {
                pm.sync(cur);
                IERC20(Currency.unwrap(cur)).transfer(address(pm), owe);
                pm.settle();
            }
        } else if (a > 0) {
            pm.take(cur, address(this), uint256(uint128(a)));
        }
    }
}

abstract contract A2Base is Test {
    PoolManager pm;
    WETH weth;
    A2Token usdg;
    A2Token nvda;
    A2Feed ethFeed;
    A2Feed usdgFeed;
    A2Feed nvdaFeed;
    FeedRegistry registry;
    StockVenue venue;
    RouteEscrow escrow;
    address registryOwner = makeAddr("registryOwner");

    uint256 signerPk = 0xA11CE;
    address signer;
    bytes32 salt = keccak256("route-1");
    bytes32 routeId;
    address user = makeAddr("user");
    address relayer = makeAddr("relayer");

    function setUp() public virtual {
        vm.warp(1_765_000_000);
        pm = new PoolManager(address(this));
        weth = new WETH();
        usdg = new A2Token("USDG", 6);
        nvda = new A2Token("NVDA", 18);
        ethFeed = new A2Feed(3000e8);
        usdgFeed = new A2Feed(1e8);
        nvdaFeed = new A2Feed(150e8); // oracle: 1 ETH = 20 NVDA
        registry = new FeedRegistry(registryOwner);
        vm.startPrank(registryOwner);
        registry.addFeed(address(0), address(ethFeed), 1 days);
        registry.addFeed(address(usdg), address(usdgFeed), 1 days);
        registry.addFeed(address(nvda), address(nvdaFeed), 3 days);
        vm.stopPrank();
        venue = new StockVenue(address(new A2NoV3Factory()), address(pm), address(weth), address(usdg));
        escrow = new RouteEscrow(address(venue), address(registry), address(usdg), address(0));
        signer = vm.addr(signerPk);
        routeId = escrow.routeIdOf(signer, salt);
    }

    function _key(address tokenB, uint24 fee, int24 spacing) internal pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(address(0)), Currency.wrap(tokenB), fee, spacing, IHooks(address(0)));
    }

    function _fundRouteEth(uint256 amt) internal {
        vm.deal(escrow.receiverOf(routeId), amt);
        escrow.collect(routeId, new address[](0));
    }

    function _order(uint8 index, uint8 kind, address token, uint256 amount) internal view returns (RouteEscrow.Order memory o) {
        o = RouteEscrow.Order({
            salt: salt,
            index: index,
            kind: kind,
            token: token,
            recipient: user,
            amount: amount,
            tokenOut: address(0),
            maxSlippageBps: 0,
            minOut: 0,
            notBefore: 0,
            expiry: uint64(block.timestamp + 1 days),
            relayerFee: 0
        });
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signOrder(RouteEscrow.Order memory o) internal view returns (bytes memory) {
        return _sign(signerPk, escrow.orderDigest(o));
    }
}
