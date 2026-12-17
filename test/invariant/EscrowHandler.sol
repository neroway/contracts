// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {FeedRegistry} from "../../src/FeedRegistry.sol";
import {IStockVenue} from "../../src/interfaces/IStockVenue.sol";
import {
    MockERC20,
    BlockableToken,
    FeeOnTransferToken,
    FalseReturnToken,
    ReentrantToken,
    MockAggregator,
    EthRejecter
} from "../mocks/Mocks.sol";

/// @notice Venue for the harness: pays fair value from the feeds' current answers minus 0.3 %, or misbehaves on
///         purpose. It keeps the input.
contract OracleVenue is IStockVenue {
    uint8 public constant NORMAL = 0;
    uint8 public constant SHORT = 1;
    uint8 public constant TO_CALLER = 2;
    uint8 public constant UNDERPULL = 3;
    uint8 public constant REVERTS = 4;

    FeedRegistry public immutable registry;
    uint8 public mode;

    constructor(FeedRegistry r) {
        registry = r;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function _p(address t) internal view returns (uint256 p, uint256 d) {
        (address agg,) = registry.feedOf(t);
        int256 a = MockAggregator(agg).answer();
        require(a > 0, "feed");
        return (uint256(a), MockAggregator(agg).decimals());
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256, address recipient)
        external
        payable
        returns (uint256 out)
    {
        require(mode != REVERTS, "venue down");
        if (tokenIn != address(0)) {
            IERC20(tokenIn).transferFrom(msg.sender, address(this), mode == UNDERPULL ? amountIn / 2 : amountIn);
        }
        (uint256 pIn, uint256 fIn) = _p(tokenIn);
        (uint256 pOut, uint256 fOut) = _p(tokenOut);
        uint256 dIn = tokenIn == address(0) ? 18 : IERC20Metadata(tokenIn).decimals();
        uint256 dOut = IERC20Metadata(tokenOut).decimals();
        out = amountIn * pIn * 10 ** (fOut + dOut) / (pOut * 10 ** (fIn + dIn));
        out = out * 997 / 1000;
        if (mode == SHORT) out = out / 2;
        MockERC20(tokenOut).mint(mode == TO_CALLER ? msg.sender : recipient, out);
    }
}

/// @notice Drives the RouteEscrow through every action a route sees, with ghost state per route and token and a
///         violation flag per invariant id in contracts/INVARIANTS.md.
contract EscrowHandler is Test {
    uint256 internal constant NR = 12; // 4 signers x 3 salts
    uint256 internal constant MAXU = type(uint256).max;
    uint32 internal constant MAX_AGE = 26 hours;

    RouteEscrow public escrow;
    RouteEscrow public bare;
    FeedRegistry public registry;
    OracleVenue public venue;
    MockERC20 public usdg;
    MockERC20 public tkn;
    FeeOnTransferToken public fot;
    FalseReturnToken public fls;
    ReentrantToken public hook;
    BlockableToken public nvda;
    BlockableToken public spy;
    BlockableToken public unfed; // a stock token with no feed
    MockAggregator public ethFeed;
    MockAggregator public usdgFeed;
    MockAggregator public nvdaFeed;
    MockAggregator public spyFeed;
    address public regOwner;
    EthRejecter public rejecter;

    uint256[NR] internal pks;
    bytes32[NR] public salts;
    bytes32[NR] public rids;
    address[NR] public receivers0;
    address[] public tokens; // ETH, USDG, TKN, FOT, FALSE, HOOK
    address[] public stocks; // NVDA, SPY
    address[] public people;
    address[] public relayers;
    MockAggregator[4] internal feeds;
    int256[4] internal basePrice;
    address[4] internal feedToken;
    address[4] internal firstAgg;

    uint256 public clock;
    mapping(uint256 => uint256) public nextIndex;
    mapping(bytes32 => mapping(uint8 => uint256)) public execCount;
    mapping(bytes32 => mapping(uint8 => bool)) public invalidatedIdx;

    // ghosts
    mapping(uint256 => mapping(address => uint256)) public sentToReceiver;
    mapping(uint256 => mapping(address => uint256)) public pushed;
    mapping(uint256 => mapping(address => uint256)) public credited;
    mapping(uint256 => mapping(address => uint256)) public debited;
    mapping(address => uint256) public donated;

    struct Pending {
        RouteEscrow.Order o;
        bytes sig;
        uint256 r;
    }

    Pending[] internal pending;

    // counters
    uint256 public nCollect;
    uint256 public nCollectRevert;
    uint256 public nSend;
    uint256 public nSweep;
    uint256 public nSwap;
    uint256 public nFail;
    uint256 public nRetried;
    uint256 public nInvalidate;
    uint256 public nTamper;
    uint256 public nCross;
    uint256 public nReentry;
    uint256 public nRouteToRoute;
    uint256 public nStockRefused;
    uint256 public nNoVenue;
    uint256 public nFeedRejected;
    uint256 public nFalseRejected;
    uint256 public nFR;
    uint256 public nDonate;
    uint256 public nWholeRefused;
    uint256 public nRescue;
    uint256 public nRescueRefused;
    uint256 public nRescueToReceiverRefused;

    // violations (one per invariant id)
    bool public vAC2;
    bool public vAC3;
    bool public vAC4;
    bool public vAU1;
    bool public vAU2;
    bool public vAU3;
    bool public vAU4;
    bool public vTM1;
    bool public vTM2;
    bool public vRC3;
    bool public vRC4;
    bool public vST1;
    bool public vST2;
    bool public vST3;
    bool public vST4;
    bool public vHT1;
    bool public vHT2;
    bool public vHT3;
    bool public vRL1;
    bool public vRL2;
    bool public vFR;
    bool public vAC5;
    bool public vRC5;
    bool public vRC6;
    string public lastViolation;

    constructor() {
        clock = 1_800_000_000;
        vm.warp(clock);
        regOwner = makeAddr("regOwner");
        usdg = new MockERC20("Global Dollar", "USDG", 6);
        tkn = new MockERC20("Token", "TKN", 18);
        fot = new FeeOnTransferToken();
        fls = new FalseReturnToken();
        hook = new ReentrantToken();
        nvda = new BlockableToken("NVIDIA", "NVDA");
        spy = new BlockableToken("SPDR", "SPY");
        unfed = new BlockableToken("Unfed", "UNF");
        ethFeed = new MockAggregator(8, 2000e8);
        usdgFeed = new MockAggregator(8, 1e8);
        nvdaFeed = new MockAggregator(8, 180e8);
        spyFeed = new MockAggregator(8, 600e8);
        registry = new FeedRegistry(regOwner);
        vm.startPrank(regOwner);
        registry.addFeed(address(0), address(ethFeed), MAX_AGE);
        registry.addFeed(address(usdg), address(usdgFeed), MAX_AGE);
        registry.addFeed(address(nvda), address(nvdaFeed), MAX_AGE);
        registry.addFeed(address(spy), address(spyFeed), MAX_AGE);
        vm.stopPrank();
        venue = new OracleVenue(registry);
        escrow = new RouteEscrow(address(venue), address(registry), address(usdg), address(0));
        bare = new RouteEscrow(address(0), address(0), address(0), address(0));
        rejecter = new EthRejecter();

        feeds = [ethFeed, usdgFeed, nvdaFeed, spyFeed];
        basePrice = [int256(2000e8), 1e8, 180e8, 600e8];
        feedToken = [address(0), address(usdg), address(nvda), address(spy)];
        for (uint256 i; i < 4; ++i) firstAgg[i] = address(feeds[i]);

        for (uint256 i; i < NR; ++i) {
            pks[i] = 0x1000 + (i / 3);
            salts[i] = keccak256(abi.encode("salt", i % 3));
            rids[i] = keccak256(abi.encode(vm.addr(pks[i]), salts[i]));
            receivers0[i] = escrow.receiverOf(rids[i]);
        }
        tokens = [address(0), address(usdg), address(tkn), address(fot), address(fls), address(hook)];
        stocks = [address(nvda), address(spy)];
        people = [makeAddr("alice"), makeAddr("bob"), makeAddr("carol")];
        relayers = [makeAddr("relayer0"), makeAddr("relayer1"), makeAddr("relayer2")];
    }

    // ================================================================== views for the test

    function routeId(uint256 r) external view returns (bytes32) {
        return rids[r];
    }

    function nRoutes() external pure returns (uint256) {
        return NR;
    }

    function tokenCount() external view returns (uint256) {
        return tokens.length;
    }

    function tokenAt(uint256 i) external view returns (address) {
        return tokens[i];
    }

    function stockAt(uint256 i) external view returns (address) {
        return stocks[i];
    }

    function pendingCount() external view returns (uint256) {
        return pending.length;
    }

    function feedUnchanged() external view returns (bool) {
        for (uint256 i; i < 4; ++i) {
            (address agg, uint32 age) = registry.feedOf(feedToken[i]);
            if (agg != firstAgg[i] || age != MAX_AGE) return false;
        }
        return true;
    }

    function anyViolation() external view returns (bool) {
        return vAC2 || vAC3 || vAC4 || vAU1 || vAU2 || vAU3 || vAU4 || vTM1 || vTM2 || vRC3 || vRC4 || vST1 || vST2
            || vST3 || vST4 || vHT1 || vHT2 || vHT3 || vRL1 || vRL2 || vFR || vAC5 || vRC5 || vRC6;
    }

    // ================================================================== helpers

    function _tick() internal {
        vm.warp(clock);
    }

    function _flag(string memory why) internal {
        lastViolation = why;
    }

    function _bal(address t, address who) internal view returns (uint256) {
        if (t == address(0)) return who.balance;
        if (t == address(fls)) return fls.balanceOf(who);
        return IERC20(t).balanceOf(who);
    }

    function _all() internal view returns (address[] memory a) {
        a = new address[](tokens.length + stocks.length);
        for (uint256 i; i < tokens.length; ++i) a[i] = tokens[i];
        for (uint256 i; i < stocks.length; ++i) a[tokens.length + i] = stocks[i];
    }

    function _snap() internal view returns (uint256[] memory s) {
        address[] memory a = _all();
        s = new uint256[](NR * a.length + NR);
        for (uint256 r; r < NR; ++r) {
            for (uint256 t; t < a.length; ++t) s[r * a.length + t] = escrow.balanceOf(rids[r], a[t]);
            s[NR * a.length + r] = escrow.usedBitmap(rids[r]);
        }
    }

    function _sameSnap(uint256[] memory a, uint256[] memory b) internal pure returns (bool) {
        for (uint256 i; i < a.length; ++i) if (a[i] != b[i]) return false;
        return true;
    }

    function _receiverIndex(address who) internal view returns (bool, uint256) {
        for (uint256 i; i < NR; ++i) if (receivers0[i] == who) return (true, i);
        return (false, 0);
    }

    function _sign(RouteEscrow e, RouteEscrow.Order memory o, uint256 pk) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, e.orderDigest(o));
        return abi.encodePacked(r, s, v);
    }

    function _signDigest(bytes32 d, uint256 pk) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        return abi.encodePacked(r, s, v);
    }

    function _copy(RouteEscrow.Order memory o) internal pure returns (RouteEscrow.Order memory) {
        return abi.decode(abi.encode(o), (RouteEscrow.Order));
    }

    function _freshIndex(uint256 r) internal returns (uint8 idx, bool fresh) {
        if (nextIndex[r] > 255) return (uint8(nextIndex[r] % 256), false);
        idx = uint8(nextIndex[r]);
        nextIndex[r]++;
        fresh = true;
    }

    function _baseOrder(uint256 r, uint8 idx, uint8 kind, address token, address recipient, uint256 amount)
        internal
        view
        returns (RouteEscrow.Order memory o)
    {
        o = RouteEscrow.Order({
            salt: salts[r],
            index: idx,
            kind: kind,
            token: token,
            recipient: recipient,
            amount: amount,
            tokenOut: address(0),
            maxSlippageBps: 0,
            minOut: 0,
            notBefore: uint64(clock - 1 hours),
            expiry: uint64(clock + 5 days),
            relayerFee: 0
        });
    }

    // ================================================================== actions

    function fundReceiver(uint256 rs, uint256 ts, uint256 amt) public {
        _tick();
        uint256 r = rs % NR;
        address t = tokens[ts % tokens.length];
        address rc = receivers0[r];
        uint256 before = _bal(t, rc);
        if (t == address(0)) {
            vm.deal(rc, rc.balance + bound(amt, 1, 50 ether));
        } else if (t == address(usdg)) {
            usdg.mint(rc, bound(amt, 1, 1_000_000e6));
        } else if (t == address(fls)) {
            fls.mint(rc, bound(amt, 1, 1_000_000 ether));
        } else {
            MockERC20(t).mint(rc, bound(amt, 1, 1_000_000 ether));
        }
        sentToReceiver[r][t] += _bal(t, rc) - before;
    }

    function collect(uint256 rs, uint256 mask) public {
        _tick();
        uint256 r = rs % NR;
        address[] memory list = new address[](8);
        uint256 n;
        for (uint256 i; i < tokens.length; ++i) if ((mask >> i) & 1 == 1) list[n++] = tokens[i];
        if ((mask >> 6) & 1 == 1) list[n++] = tokens[(mask >> 9) % tokens.length]; // a duplicate
        bool withStock = (mask >> 7) & 3 == 3 && (mask >> 12) % 4 == 0;
        if (withStock) list[n++] = stocks[(mask >> 14) % 2];
        assembly ("memory-safe") {
            mstore(list, n)
        }
        bool falseFails;
        for (uint256 i; i < n; ++i) {
            if (list[i] == address(fls) && fls.failing() && fls.balanceOf(receivers0[r]) > 0) falseFails = true;
        }
        _doCollect(r, list, withStock, falseFails);
        // RC-3: a second call right after credits nothing new
        if ((mask >> 16) & 1 == 1) {
            uint256[] memory s1 = _snap();
            try escrow.collect(rids[r], list) {
                if (!_sameSnap(s1, _snap())) {
                    vRC3 = true;
                    _flag("RC-3 repeated collect credited again");
                }
            } catch {}
        }
    }

    function _doCollect(uint256 r, address[] memory list, bool withStock, bool falseFails) internal {
        address[] memory a = _all();
        uint256[] memory rcvBefore = new uint256[](a.length);
        uint256[] memory escBefore = new uint256[](a.length);
        for (uint256 t; t < a.length; ++t) {
            rcvBefore[t] = _bal(a[t], receivers0[r]);
            escBefore[t] = _bal(a[t], address(escrow));
        }
        uint256[] memory s0 = _snap();
        try escrow.collect(rids[r], list) {
            nCollect++;
            if (withStock) {
                vST1 = true;
                _flag("ST-1 collect took a stock token");
            }
            if (falseFails) {
                vHT2 = true;
                _flag("HT-2 false-returning token credited");
            }
            uint256[] memory s1 = _snap();
            for (uint256 rr; rr < NR; ++rr) {
                for (uint256 t; t < a.length; ++t) {
                    uint256 i = rr * a.length + t;
                    if (rr != r && s1[i] != s0[i]) {
                        vAC4 = true;
                        _flag("AC-4 collect touched another route");
                    }
                    if (rr == r && s1[i] < s0[i]) {
                        vAC4 = true;
                        _flag("AC-4 collect lowered a balance");
                    }
                }
            }
            for (uint256 t; t < a.length; ++t) {
                uint256 credit = s1[r * a.length + t] - s0[r * a.length + t];
                uint256 grew = _bal(a[t], address(escrow)) - escBefore[t];
                if (credit != grew) {
                    vAC2 = true;
                    _flag("AC-2 credit differs from balance growth");
                }
                uint256 out = rcvBefore[t] - _bal(a[t], receivers0[r]);
                pushed[r][a[t]] += out;
                credited[r][a[t]] += credit;
                uint256 expect = a[t] == address(fot) ? out - out / 100 : out;
                if (credit != expect) {
                    if (a[t] == address(fot)) vHT1 = true;
                    else vRC4 = true;
                    _flag("RC-4/HT-1 credit differs from what the receiver pushed");
                }
            }
        } catch {
            nCollectRevert++;
            if (withStock) nStockRefused++;
            if (falseFails) nFalseRejected++;
            if (!_sameSnap(s0, _snap())) {
                vRL2 = true;
                _flag("failed collect changed balances");
            }
        }
    }

    function execute(uint256 rs, uint256 kindSeed, uint256 ts, uint256 amtSeed, uint256 feeSeed, uint256 timeSeed, uint256 recSeed)
        public
    {
        _tick();
        uint256 r = rs % NR;
        uint8 kind = uint8(kindSeed % 3);
        address t;
        address tokenOut;
        if (kind == 1) {
            t = ts & 1 == 0 ? address(0) : address(usdg);
            tokenOut = stocks[(ts >> 1) % 2];
            if ((ts >> 3) % 12 == 0) tokenOut = address(unfed);
        } else {
            t = tokens[ts % tokens.length];
        }
        uint256 bal = escrow.balanceOf(rids[r], t);
        uint256 fee = feeSeed % 4 == 0 ? 0 : feeSeed % (bal / 100 + 2);
        uint256 amount;
        if (kind == 2 || amtSeed % 5 == 0) amount = MAXU;
        else if (amtSeed % 9 == 0) amount = bal + 1 + amtSeed % 1000;
        else amount = bal > fee + 1 ? 1 + amtSeed % (bal - fee) : 1 + amtSeed % 100;

        bool reuse = timeSeed % 13 == 0 && nextIndex[r] > 0;
        uint8 idx;
        if (reuse) idx = uint8((nextIndex[r] - 1) % 256);
        else (idx,) = _freshIndex(r);

        address recipient;
        if (kind == 1) {
            recipient = people[recSeed % 3];
        } else {
            uint256 k = recSeed % 7;
            if (k < 3) recipient = people[k];
            else if (k == 3) recipient = address(rejecter);
            else if (k == 4) recipient = receivers0[(r + 1 + recSeed / 7) % NR];
            else recipient = people[0];
        }
        RouteEscrow.Order memory o = _baseOrder(r, idx, kind, t, recipient, amount);
        o.relayerFee = fee;
        if (kind == 1) {
            o.tokenOut = tokenOut;
            o.maxSlippageBps = uint16(50 + timeSeed % 450);
            if (timeSeed % 17 == 0) o.minOut = MAXU / 2;
        }
        uint256 tm = timeSeed % 10;
        if (tm == 0) o.notBefore = uint64(clock + 1 hours + timeSeed % 1 days);
        else if (tm == 1) o.expiry = uint64(clock - 1);
        _run(o, _sign(escrow, o, pks[r]), r, !reuse, relayers[feeSeed % 3]);
    }

    struct Pre {
        uint256 amount;
        bool oracleOk;
        uint256 minEff;
        uint256 relBefore;
        uint256 recBefore;
        uint256 execBefore;
        bool wasInvalid;
        bool recIsReceiver;
        uint256 recRoute;
        uint256 escNvda;
        uint256 escSpy;
    }

    function _pre(RouteEscrow.Order memory o, uint256 r, address relayer) internal view returns (Pre memory p) {
        bytes32 rid = rids[r];
        uint256 bal = escrow.balanceOf(rid, o.token);
        p.amount = o.amount == MAXU ? (bal >= o.relayerFee ? bal - o.relayerFee : 0) : o.amount;
        if (o.kind == 1 && o.maxSlippageBps <= 10_000 && p.amount > 0 && registry.hasFeed(o.tokenOut)) {
            try escrow.oracleMinimum(o.token, o.tokenOut, p.amount, o.maxSlippageBps) returns (uint256 m) {
                p.oracleOk = true;
                p.minEff = m > o.minOut ? m : o.minOut;
            } catch {}
        }
        p.relBefore = _bal(o.token, relayer);
        p.recBefore = _bal(o.kind == 1 ? o.tokenOut : o.token, o.recipient);
        p.execBefore = execCount[rid][o.index];
        p.wasInvalid = invalidatedIdx[rid][o.index];
        (p.recIsReceiver, p.recRoute) = _receiverIndex(o.recipient);
        p.escNvda = nvda.balanceOf(address(escrow));
        p.escSpy = spy.balanceOf(address(escrow));
    }

    function _run(RouteEscrow.Order memory o, bytes memory sig, uint256 r, bool store, address relayer)
        internal
        returns (bool ok)
    {
        bytes32 rid = rids[r];
        Pre memory p = _pre(o, r, relayer);
        uint256[] memory s0 = _snap();
        vm.prank(relayer);
        try escrow.execute(o, sig) {
            ok = true;
            if (o.amount == MAXU && o.kind != 2) {
                vAC5 = true;
                _flag("AC-5 whole-balance amount accepted for SEND or SWAP_STOCK");
            }
            _afterSuccess(o, r, p, s0, relayer);
        } catch {
            nFail++;
            if (o.amount == MAXU && o.kind != 2) nWholeRefused++;
            if (o.kind == 1 && !p.oracleOk && registry.hasFeed(o.tokenOut)) nFeedRejected++;
            if (!_sameSnap(s0, _snap())) {
                vRL2 = true;
                _flag("RL-2 failed execute changed state");
            }
            if (store && o.expiry >= clock && !escrow.isUsed(rid, o.index) && pending.length < 64) {
                pending.push();
                Pending storage pp = pending[pending.length - 1];
                pp.o = o;
                pp.sig = sig;
                pp.r = r;
            }
        }
    }

    function _afterSuccess(RouteEscrow.Order memory o, uint256 r, Pre memory p, uint256[] memory s0, address relayer)
        internal
    {
        bytes32 rid = rids[r];
        if (p.execBefore > 0 || p.wasInvalid) {
            vAU4 = true;
            _flag("AU-4 index executed twice or after invalidation");
        }
        if (clock < o.notBefore) {
            vTM1 = true;
            _flag("TM-1 executed before notBefore");
        }
        if (clock > o.expiry) {
            vTM2 = true;
            _flag("TM-2 executed after expiry");
        }
        if (!escrow.isUsed(rid, o.index)) {
            vAU4 = true;
            _flag("AU-4 bit not set");
        }
        // AC-3, AC-4, AU-1: exactly this route's balance of this token fell by amount + fee
        address[] memory a = _all();
        uint256[] memory s1 = _snap();
        for (uint256 rr; rr < NR; ++rr) {
            for (uint256 t; t < a.length; ++t) {
                uint256 i = rr * a.length + t;
                bool target = rr == r && a[t] == o.token;
                if (target) {
                    if (s0[i] - s1[i] != p.amount + o.relayerFee) {
                        vAC3 = true;
                        _flag("AC-3 debit differs from amount + fee");
                    }
                } else if (s1[i] != s0[i]) {
                    if (rr != r) vAU1 = true;
                    else vAC4 = true;
                    _flag("AU-1/AC-4 another balance moved");
                }
            }
        }
        debited[r][o.token] += p.amount + o.relayerFee;
        execCount[rid][o.index]++;
        // RL-1: the submitter got exactly the signed fee (a fee-on-transfer token keeps its own cut)
        uint256 relGot = _bal(o.token, relayer) - p.relBefore;
        uint256 relExpect = o.token == address(fot) ? o.relayerFee - o.relayerFee / 100 : o.relayerFee;
        if (relGot != relExpect) {
            vRL1 = true;
            _flag("RL-1 relayer fee mismatch");
        }
        if (o.kind == 1) {
            nSwap++;
            uint256 got = IERC20(o.tokenOut).balanceOf(o.recipient) - p.recBefore;
            if (!p.oracleOk) {
                if (o.tokenOut == address(unfed)) vST4 = true;
                else vST3 = true;
                _flag("ST-3/ST-4 swap ran without a valid feed");
            }
            if (got < p.minEff) {
                vST2 = true;
                _flag("ST-2 recipient got less than the effective minimum");
            }
            if (nvda.balanceOf(address(escrow)) != p.escNvda || spy.balanceOf(address(escrow)) != p.escSpy) {
                vST1 = true;
                _flag("ST-1 escrow stock balance changed");
            }
        } else {
            if (o.kind == 0) nSend++;
            else nSweep++;
            uint256 got = _bal(o.token, o.recipient) - p.recBefore;
            uint256 expect = o.token == address(fot) ? p.amount - p.amount / 100 : p.amount;
            if (got != expect) {
                vRL1 = true;
                _flag("payout differs from amount");
            }
            if (p.recIsReceiver) {
                nRouteToRoute++;
                sentToReceiver[p.recRoute][o.token] += got;
            }
        }
    }

    /// @dev RESCUE: a stock token sits in a Receiver (collect refuses it); the signer sends it from the Receiver.
    function rescue(uint256 rs, uint256 ss, uint256 amtSeed, uint256 feeSeed, uint256 recSeed) public {
        _tick();
        uint256 r = rs % NR;
        address rc = receivers0[r];
        bool stock = ss % 5 != 0;
        address t = stock ? stocks[ss % 2] : tokens[(ss >> 8) % tokens.length];
        if (stock && amtSeed % 3 != 0) BlockableToken(t).mint(rc, bound(amtSeed >> 8, 1, 1_000 ether));
        uint256 held = _bal(t, rc);
        uint256 fee = feeSeed % 3 == 0 ? 0 : feeSeed % (held / 50 + 2);
        uint256 amount = amtSeed % 4 == 0 ? MAXU : 1 + (amtSeed >> 16) % (held + 2);
        address recipient = recSeed % 5 < 3 ? people[recSeed % 5] : receivers0[(r + 1 + recSeed / 5) % NR];
        if (recipient == rc) recipient = people[0];
        bool recDeployed = recipient.code.length > 0;
        (uint8 idx,) = _freshIndex(r);
        RouteEscrow.Order memory o = _baseOrder(r, idx, 3, t, recipient, amount);
        o.relayerFee = fee;
        address relayer = relayers[feeSeed % 3];
        bool wasUsed = escrow.isUsed(rids[r], idx);
        uint256[] memory s0 = _snap();
        uint256[3] memory b0 = [_bal(t, recipient), _bal(t, relayer), _bal(t, address(escrow))];
        bytes memory sig = _sign(escrow, o, pks[r]); // before the prank: _sign makes an external call
        vm.prank(relayer);
        try escrow.execute(o, sig) {
            nRescue++;
            execCount[rids[r]][idx]++;
            uint256 pay = amount == MAXU ? held - fee : amount;
            if (!stock || wasUsed) {
                vRC5 = true;
                _flag("RC-5 rescue of a collectable token or of a used index");
            }
            if (recDeployed) {
                vRC6 = true;
                _flag("RC-6 stock output paid to a deployed Receiver");
            }
            uint256[] memory s1 = _snap();
            for (uint256 i; i < NR * _all().length; ++i) {
                if (s1[i] != s0[i]) {
                    vRC5 = true;
                    _flag("RC-5 rescue moved an escrow balance");
                }
            }
            if (_bal(t, recipient) - b0[0] != pay) {
                vRC5 = true;
                _flag("RC-5 recipient got a different amount");
            }
            if (_bal(t, relayer) - b0[1] != fee) {
                vRC5 = true;
                _flag("RC-5 relayer got a different fee");
            }
            if (held - _bal(t, rc) != pay + fee) {
                vRC5 = true;
                _flag("RC-5 receiver paid a different total");
            }
            if (_bal(t, address(escrow)) != b0[2] || !escrow.isUsed(rids[r], idx)) {
                vRC5 = true;
                _flag("RC-5 escrow balance moved or index not used");
            }
        } catch (bytes memory err) {
            if (!stock) nRescueRefused++;
            if (bytes4(err) == RouteEscrow.BadRecipient.selector) nRescueToReceiverRefused++;
            if (!_sameSnap(s0, _snap()) || _bal(t, rc) != held) {
                vRL2 = true;
                _flag("RL-2 failed rescue changed state");
            }
        }
    }

    function retryPending(uint256 seed) public {
        _tick();
        if (pending.length == 0) return;
        uint256 i = seed % pending.length;
        Pending memory p = pending[i];
        bytes32 rid = rids[p.r];
        if (p.o.expiry < clock || escrow.isUsed(rid, p.o.index)) {
            _drop(i);
            return;
        }
        if (_run(p.o, p.sig, p.r, false, relayers[seed % 3])) {
            nRetried++;
            _drop(i);
        }
    }

    function _drop(uint256 i) internal {
        pending[i] = pending[pending.length - 1];
        pending.pop();
    }

    function invalidate(uint256 rs, uint256 idxSeed) public {
        _tick();
        uint256 r = rs % NR;
        uint8[] memory idx = new uint8[](1 + idxSeed % 3);
        for (uint256 i; i < idx.length; ++i) {
            idx[i] = (idxSeed >> (8 + i)) & 1 == 1
                ? uint8((nextIndex[r] + i) % 256)
                : uint8((idxSeed >> (16 + 8 * i)) % 256);
        }
        bytes memory sig = _signDigest(escrow.invalidateDigest(salts[r], idx), pks[r]);
        uint256[] memory s0 = _snap();
        escrow.invalidate(salts[r], idx, sig);
        nInvalidate++;
        uint256[] memory s1 = _snap();
        address[] memory a = _all();
        for (uint256 i; i < NR * a.length; ++i) {
            if (s0[i] != s1[i]) {
                vAC4 = true;
                _flag("AC-4 invalidate moved funds");
            }
        }
        for (uint256 i; i < idx.length; ++i) {
            invalidatedIdx[rids[r]][idx[i]] = true;
            if (!escrow.isUsed(rids[r], idx[i])) {
                vAU4 = true;
                _flag("AU-4 invalidated bit not set");
            }
        }
    }

    function tamper(uint256 rs, uint256 field) public {
        _tick();
        uint256 r = rs % NR;
        address t = address(0);
        for (uint256 i; i < tokens.length; ++i) {
            if (escrow.balanceOf(rids[r], tokens[i]) > 1) {
                t = tokens[i];
                break;
            }
        }
        uint8 idx = uint8(nextIndex[r] % 256);
        RouteEscrow.Order memory o = _baseOrder(r, idx, 0, t, people[0], 1);
        bytes memory sig = _sign(escrow, o, pks[r]);
        RouteEscrow.Order memory m = _copy(o);
        uint256 f = field % 12;
        if (f == 0) m.salt = keccak256(abi.encode(field));
        else if (f == 1) m.index = uint8((uint256(idx) + 1) % 256);
        else if (f == 2) m.kind = 2;
        else if (f == 3) m.token = t == address(0) ? address(usdg) : address(0);
        else if (f == 4) m.recipient = people[1];
        else if (f == 5) m.amount = 2;
        else if (f == 6) m.tokenOut = address(nvda);
        else if (f == 7) m.maxSlippageBps = 1;
        else if (f == 8) m.minOut = 1;
        else if (f == 9) m.notBefore = o.notBefore - 1;
        else if (f == 10) m.expiry = o.expiry + 1;
        else m.relayerFee = 1;
        uint256[] memory s0 = _snap();
        try escrow.execute(m, sig) {
            vAU2 = true;
            _flag("AU-2 tampered order executed");
        } catch {}
        nTamper++;
        if (!_sameSnap(s0, _snap())) {
            vAU2 = true;
            _flag("AU-2 tampered order changed state");
        }
    }

    function crossDomain(uint256 rs, uint256 mode) public {
        _tick();
        uint256 r = rs % NR;
        uint8 idx = uint8(nextIndex[r] % 256);
        RouteEscrow.Order memory o = _baseOrder(r, idx, 0, address(0), people[0], 1);
        bytes32 domain = mode % 2 == 0
            ? keccak256(
                abi.encode(escrow.DOMAIN_TYPEHASH(), escrow.NAME_HASH(), escrow.VERSION_HASH(), block.chainid + 1, address(escrow))
            )
            : keccak256(abi.encode(escrow.DOMAIN_TYPEHASH(), escrow.NAME_HASH(), escrow.VERSION_HASH(), block.chainid, address(bare)));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domain, escrow.hashOrder(o)));
        bytes memory sig = _signDigest(digest, pks[r]);
        uint256[] memory s0 = _snap();
        try escrow.execute(o, sig) {
            vAU3 = true;
            _flag("AU-3 order signed for another domain executed");
        } catch {}
        nCross++;
        if (!_sameSnap(s0, _snap())) {
            vAU3 = true;
            _flag("AU-3 changed state");
        }
    }

    function donate(uint256 ts, uint256 amt) public {
        _tick();
        address t = [address(usdg), address(tkn), address(fot)][ts % 3];
        uint256 before = _bal(t, address(escrow));
        MockERC20(t).mint(address(escrow), bound(amt, 1, 1000 ether));
        donated[t] += _bal(t, address(escrow)) - before;
        nDonate++;
        // direct ETH is refused
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(escrow).call{value: 1}("");
        if (ok) {
            vAC4 = true;
            _flag("escrow took direct ETH");
        }
    }

    function warp(uint256 secs) public {
        clock += bound(secs, 1 minutes, 3 days);
        _tick();
    }

    function feedUpdate(uint256 fs, uint256 priceSeed, uint256 mode) public {
        _tick();
        uint256 i = fs % 4;
        MockAggregator f = feeds[i];
        uint256 m = mode % 10;
        if (m == 0) f.set(0, clock);
        else if (m == 1) f.set(-1, clock);
        else if (m == 2) f.set(basePrice[i], clock - MAX_AGE - 1 - (mode >> 8) % 1 days);
        else if (m == 3) f.set(basePrice[i], 0);
        else f.set(basePrice[i] * int256(80 + priceSeed % 41) / 100, clock - (mode >> 8) % 2 hours);
    }

    /// @dev Brings the outside world back to normal so pending orders can succeed.
    function heal(uint256 seed) public {
        _tick();
        for (uint256 i; i < 4; ++i) {
            feeds[i].set(basePrice[i] * int256(90 + (seed >> (8 * i)) % 21) / 100, clock);
        }
        venue.setMode(0);
        for (uint256 i; i < people.length; ++i) {
            nvda.setBlocked(people[i], false);
            spy.setBlocked(people[i], false);
        }
        fls.setFailing(false);
    }

    function setVenueMode(uint256 m) public {
        venue.setMode(uint8(m % 5));
    }

    function toggleBlock(uint256 seed) public {
        address who = people[seed % 3];
        BlockableToken s = seed & 4 == 0 ? nvda : spy;
        s.setBlocked(who, !s.blocked(who));
    }

    function toggleFalse() public {
        fls.setFailing(!fls.failing());
    }

    /// @dev HT-3: the token calls back into the escrow during the payout.
    function reentrantExecute(uint256 rs, uint256 amtSeed, uint256 mode) public {
        _tick();
        uint256 r = rs % NR;
        bytes32 rid = rids[r];
        uint256 bal = escrow.balanceOf(rid, address(hook));
        if (bal < 2) {
            fundReceiver(r, 5, amtSeed | 2);
            address[] memory l = new address[](1);
            l[0] = address(hook);
            _doCollect(r, l, false, false);
            bal = escrow.balanceOf(rid, address(hook));
            if (bal < 2) return;
        }
        (uint8 idx, bool fresh) = _freshIndex(r);
        if (!fresh) return;
        RouteEscrow.Order memory o = _baseOrder(r, idx, 0, address(hook), people[amtSeed % 3], 1 + amtSeed % (bal / 2));
        bytes memory sig = _sign(escrow, o, pks[r]);
        bytes memory payload = mode % 2 == 0
            ? abi.encodeCall(RouteEscrow.execute, (o, sig))
            : abi.encodeCall(RouteEscrow.collect, (rid, tokens));
        hook.arm(address(escrow), payload);
        uint256 attempts = hook.reentryAttempts();
        bool ok = _run(o, sig, r, false, relayers[0]);
        hook.disarm();
        nReentry++;
        if (ok && hook.reentryAttempts() > attempts && hook.lastReentrySucceeded()) {
            vHT3 = true;
            _flag("HT-3 reentrant call succeeded");
        }
        if (execCount[rid][idx] > 1) {
            vHT3 = true;
            _flag("HT-3 order ran twice");
        }
    }

    /// @dev ST-4: no venue on the bare escrow; FR-1 and FR-2 on the registry.
    function noVenueAndRegistry(uint256 rs, uint256 seed) public {
        _tick();
        uint256 r = rs % NR;
        vm.deal(bare.receiverOf(rids[r]), 1 ether);
        bare.collect(rids[r], new address[](0));
        RouteEscrow.Order memory o = _baseOrder(r, uint8(seed % 256), 1, address(0), people[0], 0.1 ether);
        o.tokenOut = address(nvda);
        o.maxSlippageBps = 500;
        bytes memory sig = _sign(bare, o, pks[r]);
        try bare.execute(o, sig) {
            vST4 = true;
            _flag("ST-4 swap ran without a venue");
        } catch {
            nNoVenue++;
        }
        // FR-2: a stranger cannot add, the owner cannot replace
        address fake = address(new MockAggregator(8, 1));
        vm.prank(people[seed % 3]);
        try registry.addFeed(address(uint160(seed)), fake, 1 hours) {
            vFR = true;
            _flag("FR-2 stranger added a feed");
        } catch {}
        vm.prank(regOwner);
        try registry.addFeed(feedToken[seed % 4], fake, 1 hours) {
            vFR = true;
            _flag("FR-1 owner replaced a feed");
        } catch {}
        nFR++;
    }
}
