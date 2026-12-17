// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {IUniswapV3Factory, IUniswapV3Pool} from "../../src/interfaces/IUniswapV3.sol";
import {FeedRegistry} from "../../src/FeedRegistry.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";

interface IAccessControlsRegistry {
    function isBlocked(address account) external view returns (bool);
}

/// @notice Measures the gas one venue quote uses on a real candidate: the same exact-input swap with the same price
///         limit, reverted with its result, after the same slot0 and liquidity reads. Run with `--isolate`, so each
///         measurement starts cold (an upper bound on what the venue's quote needs).
contract QuoteMeter is IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager public immutable pm;

    error Q(uint256 paid, uint256 got);

    struct V4Q {
        PoolKey key;
        bool zfo;
        uint256 amt;
        uint160 limit;
    }

    constructor(address pm_) {
        pm = IPoolManager(pm_);
    }

    function v3(address pool, bool zfo, uint256 amt, uint160 limit) external returns (uint256 used, bool ok, uint256 got) {
        (uint160 sqrtP,,,,,,) = IUniswapV3Pool(pool).slot0();
        IUniswapV3Pool(pool).liquidity();
        if (zfo ? sqrtP <= limit : sqrtP >= limit) return (0, false, 0);
        uint256 g = gasleft();
        try IUniswapV3Pool(pool).swap(address(this), zfo, int256(amt), limit, "") {} catch (bytes memory r) {
            (ok, got) = _decode(r, amt);
        }
        used = g - gasleft();
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external pure {
        uint256 paid = uint256(a0 > 0 ? a0 : a1);
        int256 out = a0 > 0 ? a1 : a0;
        revert Q(paid, out < 0 ? uint256(-out) : 0);
    }

    function v4(PoolKey calldata key, bool zfo, uint256 amt, uint160 limit)
        external
        returns (uint256 used, bool ok, uint256 got)
    {
        (uint160 sqrtP,,,) = pm.getSlot0(key.toId());
        pm.getLiquidity(key.toId());
        if (zfo ? sqrtP <= limit : sqrtP >= limit) return (0, false, 0);
        uint256 g = gasleft();
        try pm.unlock(abi.encode(V4Q(key, zfo, amt, limit))) {} catch (bytes memory r) {
            (ok, got) = _decode(r, amt);
        }
        used = g - gasleft();
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        V4Q memory d = abi.decode(raw, (V4Q));
        BalanceDelta delta = pm.swap(
            d.key, IPoolManager.SwapParams({zeroForOne: d.zfo, amountSpecified: -int256(d.amt), sqrtPriceLimitX96: d.limit}), ""
        );
        int128 i = d.zfo ? delta.amount0() : delta.amount1();
        int128 o = d.zfo ? delta.amount1() : delta.amount0();
        revert Q(i < 0 ? uint256(uint128(-i)) : 0, o > 0 ? uint256(uint128(o)) : 0);
    }

    function _decode(bytes memory r, uint256 amt) internal pure returns (bool ok, uint256 got) {
        if (r.length != 68 || bytes4(r) != Q.selector) return (false, 0);
        uint256 paid;
        assembly ("memory-safe") {
            paid := mload(add(r, 36))
            got := mload(add(r, 68))
        }
        ok = paid == amt;
    }
}

/// @notice Robinhood Chain mainnet (4663) at the latest block: real Chainlink feeds, real Uniswap v3 and v4 pools,
///         real stock tokens. Needs FORK_RPC_4663 (a relay in front of a node that serves recent state).
contract RobinhoodForkTest is Test {
    using stdStorage for StdStorage;
    using PoolIdLibrary for PoolKey;

    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant ETH_FEED = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address constant USDG_FEED = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    address constant STOCK_REGISTRY = 0xe10b6f6B275de231345c20D14Ab812db62151b00;
    uint32 constant MAX_AGE = 26 hours;

    struct Stock {
        string sym;
        address token;
        address feed; // the 24/7 feed where one exists
    }

    Stock[] stocks;
    FeedRegistry registry;
    StockVenue venue;
    RouteEscrow escrow;
    uint256 pk = 0xA11CE;
    bytes32 salt = keccak256("fork-route");
    bytes32 rid;
    address alice = makeAddr("neroway-fork-recipient");
    uint8 nextIdx;

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC_4663", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        stocks.push(Stock("NVDA", 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC, 0x321A36e441DfBadA01Aa6f9884F14a344E133D1F));
        stocks.push(Stock("SPY", 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C, 0x319724394D3A0e3669269846abE664Cd621f9f6A));
        stocks.push(Stock("COIN", 0x6330D8C3178a418788dF01a47479c0ce7CCF450b, 0xA3a468A452940B7D6b69991207B508c609a98Ef2));
        stocks.push(Stock("AAPL", 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9, 0x6B22A786bAa607d76728168703a39Ea9C99f2cD0));
        stocks.push(Stock("META", 0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35, 0x7C38C00C30BEe9378381E7B6135d7283356D71b1));
        stocks.push(Stock("TSLA", 0x322F0929c4625eD5bAd873c95208D54E1c003b2d, 0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37));
        stocks.push(Stock("MU", 0xfF080c8ce2E5feadaCa0Da81314Ae59D232d4afD, 0x425EEFdCf05ed6526C3cE61Af99429A228a6d596));
        stocks.push(Stock("AMZN", 0x12f190a9F9d7D37a250758b26824B97CE941bF54, 0xD5a1508ceD74c084eBf3cBe853e2C968fB2a651C));
        stocks.push(Stock("SGOV", 0x92FD66527192E3e61d4DDd13322Aa222DE86F9B5, 0xa0DF4ee0fFf975306345875E3548Fcc519577A11));

        registry = new FeedRegistry(address(this));
        registry.addFeed(address(0), ETH_FEED, MAX_AGE);
        registry.addFeed(USDG, USDG_FEED, MAX_AGE);
        for (uint256 i; i < stocks.length; ++i) registry.addFeed(stocks[i].token, stocks[i].feed, MAX_AGE);
        venue = new StockVenue(V3_FACTORY, POOL_MANAGER, WETH, USDG);
        escrow = new RouteEscrow(address(venue), address(registry), USDG, address(0));
        rid = keccak256(abi.encode(vm.addr(pk), salt));
    }

    // ------------------------------------------------------------------ helpers

    function _age(address feed) internal view returns (int256 answer, uint256 age) {
        (, int256 a,, uint256 upd,) = IAggregatorV3(feed).latestRoundData();
        return (a, block.timestamp - upd);
    }

    function _fundRoute(uint256 ethAmount, uint256 ethForUsdg) internal {
        address rc = escrow.receiverOf(rid);
        vm.deal(rc, ethAmount);
        if (ethForUsdg > 0) {
            // the route's USDG comes from a real swap: ETH into USDG through the venue, paid to the receiver
            vm.deal(address(this), ethForUsdg);
            uint256 floor = escrow.oracleMinimum(address(0), USDG, ethForUsdg, 300);
            venue.swap{value: ethForUsdg}(address(0), USDG, ethForUsdg, floor, rc);
        }
        address[] memory ts = new address[](1);
        ts[0] = USDG;
        escrow.collect(rid, ts);
    }

    function _order(address tin, address tout, uint256 amount, uint16 slip, address to)
        internal
        returns (RouteEscrow.Order memory o)
    {
        o = RouteEscrow.Order({
            salt: salt,
            index: nextIdx++,
            kind: 1,
            token: tin,
            recipient: to,
            amount: amount,
            tokenOut: tout,
            maxSlippageBps: slip,
            minOut: 0,
            notBefore: uint64(block.timestamp - 60),
            expiry: uint64(block.timestamp + 4 days),
            relayerFee: 0
        });
    }

    function _sign(RouteEscrow.Order memory o) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, escrow.orderDigest(o));
        return abi.encodePacked(r, s, v);
    }

    // ------------------------------------------------------------------ feeds

    function test_fork_feedsLive() public view {
        (int256 eth, uint256 ethAge) = _age(ETH_FEED);
        (int256 usd, uint256 usdAge) = _age(USDG_FEED);
        assertEq(IAggregatorV3(ETH_FEED).decimals(), 8);
        assertEq(IAggregatorV3(USDG_FEED).decimals(), 8);
        console2.log("ETH/USD answer, age s", uint256(eth), ethAge);
        console2.log("USDG/USD answer, age s", uint256(usd), usdAge);
        assertGt(eth, 0);
        assertLt(ethAge, MAX_AGE, "ETH/USD fresh");
        assertLt(usdAge, MAX_AGE, "USDG/USD fresh");
        assertApproxEqRel(uint256(usd), 1e8, 0.02e18, "USDG near 1 USD");
        for (uint256 i; i < stocks.length; ++i) {
            (int256 a, uint256 age) = _age(stocks[i].feed);
            assertEq(IAggregatorV3(stocks[i].feed).decimals(), 8);
            assertGt(a, 0);
            console2.log(stocks[i].sym, uint256(a), age);
        }
    }

    // ------------------------------------------------------------------ swaps through real pools

    function test_fork_stockSwaps() public {
        _fundRoute(2 ether, 0.5 ether);
        uint256 usdgBal = escrow.balanceOf(rid, USDG);
        console2.log("route USDG after a real ETH->USDG swap", usdgBal);
        assertGt(usdgBal, 0);

        // (stock index, input, amount, slippage bps)
        uint256 ok;
        uint256 v3;
        uint256 v4;
        uint256[5] memory ethLegs = [uint256(0), 1, 2, 3, 4]; // NVDA, SPY, COIN, AAPL, META
        for (uint256 i; i < ethLegs.length; ++i) {
            (bool s, bool isV4) = _swap(stocks[ethLegs[i]], address(0), 0.03 ether, 300);
            if (s) {
                ok++;
                isV4 ? v4++ : v3++;
            }
        }
        uint256[6] memory usdLegs = [uint256(1), 3, 5, 6, 7, 2]; // SPY, AAPL, TSLA, MU, AMZN, COIN
        for (uint256 i; i < usdLegs.length; ++i) {
            (bool s, bool isV4) = _swap(stocks[usdLegs[i]], USDG, 40e6, 300);
            if (s) {
                ok++;
                isV4 ? v4++ : v3++;
            }
        }
        console2.log("swaps ok / v3 / v4", ok, v3, v4);
        assertGe(ok, 5, "at least five stock swaps");
        assertGt(v3, 0, "a v3 pool was used");
        assertGt(v4, 0, "a v4 pool was used");
    }

    function _swap(Stock memory st, address tin, uint256 amount, uint16 slip) internal returns (bool ok, bool isV4) {
        (, uint256 age) = _age(st.feed);
        address to = makeAddr(string.concat("buyer-", st.sym, tin == address(0) ? "-eth" : "-usdg"));
        RouteEscrow.Order memory o = _order(tin, st.token, amount, slip, to);
        bytes memory sig = _sign(o);
        if (age > MAX_AGE) {
            vm.expectRevert();
            escrow.execute(o, sig);
            console2.log(st.sym, "feed stale, buy refused; age s", age);
            return (false, false);
        }
        uint256 minEff = escrow.oracleMinimum(tin, st.token, amount, slip);
        StockVenue.Candidate memory c = venue.bestPool(tin, st.token, amount, minEff);
        uint256 before = IERC20(st.token).balanceOf(to);
        uint256 routeBefore = escrow.balanceOf(rid, tin);
        try escrow.execute(o, sig) {
            uint256 got = IERC20(st.token).balanceOf(to) - before;
            assertGe(got, minEff, "ST-2 on a real pool");
            assertEq(IERC20(st.token).balanceOf(address(escrow)), 0, "ST-1");
            assertEq(routeBefore - escrow.balanceOf(rid, tin), amount, "AC-3");
            console2.log(string.concat(st.sym, tin == address(0) ? " <- ETH" : " <- USDG", c.isV4 ? " v4" : " v3"), got, minEff);
            console2.log("  fee tier, extra over minimum (bps)", uint256(c.isV4 ? c.key.fee : _v3fee(c.v3Pool)), (got - minEff) * 10_000 / minEff);
            return (true, c.isV4);
        } catch (bytes memory err) {
            console2.log(string.concat(st.sym, " swap reverted"), c.found ? 1 : 0);
            console2.logBytes(err);
            assertEq(escrow.balanceOf(rid, tin), routeBefore, "RL-2 clean revert");
            return (false, false);
        }
    }

    function _v3fee(address pool) internal view returns (uint24) {
        (bool s, bytes memory r) = pool.staticcall(abi.encodeWithSignature("fee()"));
        return s ? abi.decode(r, (uint24)) : 0;
    }

    // ------------------------------------------------------------------ issuer-blocked recipient

    function test_fork_blockedRecipientRevertsCleanly() public {
        _fundRoute(1 ether, 0);
        address blocked = makeAddr("blocked-by-issuer");
        // The issuer's BLOCKER_ROLE key is not available; set its own mapping in the real registry instead.
        stdstore.target(STOCK_REGISTRY).sig("isBlocked(address)").with_key(blocked).checked_write(true);
        assertTrue(IAccessControlsRegistry(STOCK_REGISTRY).isBlocked(blocked));
        // the token itself refuses a plain transfer to the blocked account (sent by a real pool that holds NVDA)
        StockVenue.Candidate memory c = venue.bestPool(address(0), stocks[0].token, 0.03 ether, 0);
        address holder = c.isV4 ? POOL_MANAGER : c.v3Pool;
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("Blocked(address)")), blocked));
        IERC20(stocks[0].token).transfer(blocked, 1);
        RouteEscrow.Order memory o = _order(address(0), stocks[0].token, 0.03 ether, 300, blocked);
        bytes memory sig = _sign(o);
        uint256 bal = escrow.balanceOf(rid, address(0));
        (bool ok, bytes memory err) = address(escrow).call(abi.encodeCall(RouteEscrow.execute, (o, sig)));
        assertFalse(ok, "blocked recipient must revert");
        // a v3 pool wraps the token's revert in its own "TF"; a v4 PoolManager wraps it in WrappedError
        console2.log("escrow revert data through the pool, v4:", c.isV4);
        console2.logBytes(err);
        assertGt(err.length, 0, "reverts with data");
        if (!c.isV4) assertEq(err, abi.encodeWithSignature("Error(string)", "TF"), "v3 pool transfer failure");
        assertEq(escrow.balanceOf(rid, address(0)), bal, "route balance unchanged");
        assertFalse(escrow.isUsed(rid, o.index), "index still usable");
        assertEq(IERC20(stocks[0].token).balanceOf(address(escrow)), 0);
        // the user's final sweep returns the ETH
        RouteEscrow.Order memory s = RouteEscrow.Order({
            salt: salt,
            index: 255,
            kind: 2,
            token: address(0),
            recipient: alice,
            amount: type(uint256).max,
            tokenOut: address(0),
            maxSlippageBps: 0,
            minOut: 0,
            notBefore: 0,
            expiry: uint64(block.timestamp + 1 days),
            relayerFee: 0
        });
        escrow.execute(s, _sign(s));
        assertEq(alice.balance, bal);
    }

    // ------------------------------------------------------------------ a stale real feed blocks the buy

    function test_fork_staleFeedRefusesBuy() public {
        Stock memory st = stocks[8]; // SGOV: its feed updates on market days only
        (, uint256 age) = _age(st.feed);
        console2.log("SGOV feed age s", age);
        if (age <= MAX_AGE) {
            console2.log("SGOV feed is fresh at this block; nothing to check");
            return;
        }
        _fundRoute(0, 0.1 ether);
        RouteEscrow.Order memory o = _order(USDG, st.token, 20e6, 300, alice);
        bytes memory sig = _sign(o);
        (, , , uint256 upd, ) = IAggregatorV3(st.feed).latestRoundData();
        uint256 bal = escrow.balanceOf(rid, USDG);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, st.token, upd));
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, USDG), bal);
    }

    // ------------------------------------------------------------------ collect refuses a real stock token

    function test_fork_collectRefusesStockToken() public {
        address rc = escrow.receiverOf(rid);
        StockVenue.Candidate memory c = venue.bestPool(USDG, stocks[1].token, 1e6, 0);
        vm.prank(c.isV4 ? POOL_MANAGER : c.v3Pool);
        IERC20(stocks[1].token).transfer(rc, 1e15);
        address[] memory ts = new address[](1);
        ts[0] = stocks[1].token;
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, stocks[1].token));
        escrow.collect(rid, ts);
    }

    // ------------------------------------------------------------------ gas a real quote needs (sets QUOTE_GAS)

    /// @notice For the eleven stock swaps of `test_fork_stockSwaps` (and the same legs at 10x the amount), the gas
    ///         each existing candidate's quote uses, measured cold. Run alone with `--isolate`. QUOTE_GAS must stay
    ///         at least twice the largest full-fill quote of the real legs.
    function test_fork_quoteGasPerCandidate() public {
        QuoteMeter m = new QuoteMeter(POOL_MANAGER);
        uint256[5] memory ethLegs = [uint256(0), 1, 2, 3, 4];
        uint256[6] memory usdLegs = [uint256(1), 3, 5, 6, 7, 2];
        uint256 maxFull;
        uint256 maxAny;
        uint256 maxFull10;
        for (uint256 x; x < 2; ++x) {
            uint256 mult = x == 0 ? 1 : 10;
            for (uint256 i; i < 11; ++i) {
                bool eth = i < 5;
                Stock memory st = stocks[eth ? ethLegs[i] : usdLegs[i - 5]];
                address tin = eth ? address(0) : USDG;
                uint256 amt = (eth ? 0.03 ether : 40e6) * mult;
                uint256 minEff;
                try escrow.oracleMinimum(tin, st.token, amt, 300) returns (uint256 v) {
                    minEff = v;
                } catch {
                    minEff = 0; // feed outside the swap age: measure with no limit, the longest walk
                }
                (uint256 full, uint256 any) = _measureLeg(m, tin, st.token, amt, minEff);
                console2.log(string.concat(st.sym, eth ? " <- ETH x" : " <- USDG x"), mult, full, any);
                if (mult == 1) {
                    if (full > maxFull) maxFull = full;
                    if (any > maxAny) maxAny = any;
                } else if (full > maxFull10) {
                    maxFull10 = full;
                }
            }
        }
        console2.log("max gas of a full-fill quote, fork legs   ", maxFull);
        console2.log("max gas of any quote, fork legs           ", maxAny);
        console2.log("max gas of a full-fill quote, legs at 10x ", maxFull10);
        console2.log("QUOTE_GAS                                 ", venue.QUOTE_GAS());
        assertGe(venue.QUOTE_GAS(), 2 * maxFull, "QUOTE_GAS keeps twice the real need");
    }

    function _measureLeg(QuoteMeter m, address tin, address tout, uint256 amt, uint256 minEff)
        internal
        returns (uint256 maxFull, uint256 maxAny)
    {
        address v3In = tin == address(0) ? WETH : tin;
        uint24[4] memory fees = venue.v3Fees();
        for (uint256 f; f < 4; ++f) {
            address pool = IUniswapV3Factory(V3_FACTORY).getPool(v3In, tout, fees[f]);
            if (pool == address(0)) continue;
            (uint160 sqrtP,,,,,,) = IUniswapV3Pool(pool).slot0();
            if (sqrtP == 0 || IUniswapV3Pool(pool).liquidity() == 0) continue;
            bool zfo = v3In < tout;
            (uint256 used, bool ok,) = m.v3(pool, zfo, amt, venue.priceLimit(zfo, amt, minEff));
            if (used > maxAny) maxAny = used;
            if (ok && used > maxFull) maxFull = used;
        }
        (uint24[4] memory v4f, int24[4] memory v4s) = venue.v4Pairs();
        address[2] memory sides = tin == address(0) ? [address(0), WETH] : [tin, address(0)];
        for (uint256 sd; sd < 2; ++sd) {
            if (sd == 1 && sides[1] == address(0)) break;
            for (uint256 f; f < 4; ++f) {
                (address c0, address c1) = sides[sd] < tout ? (sides[sd], tout) : (tout, sides[sd]);
                PoolKey memory k = PoolKey(Currency.wrap(c0), Currency.wrap(c1), v4f[f], v4s[f], IHooks(address(0)));
                (uint160 sqrtP,,,) = StateLibrary.getSlot0(IPoolManager(POOL_MANAGER), k.toId());
                if (sqrtP == 0 || StateLibrary.getLiquidity(IPoolManager(POOL_MANAGER), k.toId()) == 0) continue;
                bool zfo = sides[sd] < tout;
                (uint256 used, bool ok,) = m.v4(k, zfo, amt, venue.priceLimit(zfo, amt, minEff));
                if (used > maxAny) maxAny = used;
                if (ok && used > maxFull) maxFull = used;
            }
        }
    }
}
