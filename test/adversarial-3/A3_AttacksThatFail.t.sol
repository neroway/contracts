// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {BuybackVault} from "../../src/BuybackVault.sol";
import {BaseTest} from "../Base.t.sol";
import {AdvVenueBase, AdvLP} from "../adversarial/AdvUtils.sol";
import {MockV3Pool} from "../utils/MockV3.sol";
import {MockERC20, MockAggregator, ReentrantToken, FeeOnTransferToken} from "../mocks/Mocks.sol";
import {LockSteerer} from "./A3_Utils.sol";

/// @notice Escrow-side attempts against the new RESCUE, recipient and oracle paths, on the mock venue.
contract A3_FailEscrow is BaseTest {
    bytes32 internal rid;
    address internal bob = makeAddr("bob");
    uint256 internal pk2 = 0xB0B;
    bytes32 internal salt2 = keccak256("route-2");

    function setUp() public override {
        super.setUp();
        rid = _routeId(signer, salt);
    }

    function _rescueOrder(uint8 idx, address token, address to, uint256 amount, uint256 fee)
        internal
        view
        returns (RouteEscrow.Order memory o)
    {
        o = _order(idx, 3, token, to, amount);
        o.relayerFee = fee;
    }

    /// SWAP_STOCK into a not-yet-deployed Receiver passes the code-hash check, but the stock is not locked: the
    /// owner of that route moves it out with RESCUE.
    function test_fail_undeployedReceiverRecipient_stockStillRecoverable() public {
        _fund(escrow, rid, address(0), 1 ether);
        bytes32 rid2 = _routeId(vm.addr(pk2), salt2);
        address r2 = escrow.receiverOf(rid2);
        assertEq(r2.code.length, 0);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 300);
        o.recipient = r2;
        bytes memory os = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, os);
        uint256 stuck = nvda.balanceOf(r2);
        assertGt(stuck, 0);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, address(nvda)));
        escrow.collect(rid2, _tokens(address(nvda)));
        RouteEscrow.Order memory r = _rescueOrder(0, address(nvda), bob, type(uint256).max, 0);
        r.salt = salt2;
        escrow.execute(r, _sign(escrow, r, pk2));
        assertEq(nvda.balanceOf(bob), stuck, "recovered in full");
    }

    /// A token credited before its feed existed cannot be pulled twice: RESCUE reads only the Receiver, and the
    /// credited balance still leaves only by SEND. ETH and USDG are never rescuable.
    function test_fail_rescue_cannotTouchCreditedBalanceOrCollectableTokens() public {
        MockERC20 late = new MockERC20("Late", "LATE", 18);
        late.mint(escrow.receiverOf(rid), 50e18);
        escrow.collect(rid, _tokens(address(late)));
        assertEq(escrow.balanceOf(rid, address(late)), 50e18);
        vm.prank(owner);
        registry.addFeed(address(late), address(nvdaFeed), MAX_AGE);

        RouteEscrow.Order memory r = _rescueOrder(0, address(late), bob, type(uint256).max, 0);
        bytes memory sig = _sign(escrow, r, signerPk);
        vm.expectRevert(RouteEscrow.ZeroAmount.selector);
        escrow.execute(r, sig);
        assertEq(late.balanceOf(address(escrow)), 50e18, "escrow custody untouched");

        r = _rescueOrder(1, address(usdg), bob, 1, 0);
        sig = _sign(escrow, r, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.NotRescuable.selector, address(usdg)));
        escrow.execute(r, sig);
        r = _rescueOrder(1, address(0), bob, 1, 0);
        sig = _sign(escrow, r, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.NotRescuable.selector, address(0)));
        escrow.execute(r, sig);

        RouteEscrow.Order memory s = _order(2, 0, address(late), bob, 50e18);
        escrow.execute(s, _sign(escrow, s, signerPk));
        assertEq(late.balanceOf(bob), 50e18, "credited stock leaves by SEND");
    }

    /// A stock token with a transfer hook re-enters the escrow during RESCUE's push: a second signed order and a
    /// collect both fail under the transient guard.
    function test_fail_rescue_reentrantStockToken() public {
        ReentrantToken hook = new ReentrantToken();
        vm.prank(owner);
        registry.addFeed(address(hook), address(nvdaFeed), MAX_AGE);
        hook.mint(escrow.receiverOf(rid), 10e18);
        _fund(escrow, rid, address(0), 1 ether);

        RouteEscrow.Order memory send = _order(5, 0, address(0), bob, 1 ether);
        hook.arm(address(escrow), abi.encodeCall(RouteEscrow.execute, (send, _sign(escrow, send, signerPk))));
        RouteEscrow.Order memory r = _rescueOrder(0, address(hook), alice, type(uint256).max, 1e18);
        bytes memory rs = _sign(escrow, r, signerPk);
        vm.prank(relayer);
        escrow.execute(r, rs);
        assertGt(hook.reentryAttempts(), 0);
        assertFalse(hook.lastReentrySucceeded(), "execute re-entry blocked");
        assertFalse(escrow.isUsed(rid, 5));
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
        assertEq(hook.balanceOf(alice), 9e18);
        assertEq(hook.balanceOf(relayer), 1e18);

        hook.mint(escrow.receiverOf(rid), 1e18);
        hook.arm(address(escrow), abi.encodeCall(RouteEscrow.collect, (rid, new address[](0))));
        r = _rescueOrder(1, address(hook), alice, type(uint256).max, 0);
        escrow.execute(r, _sign(escrow, r, signerPk));
        assertFalse(hook.lastReentrySucceeded(), "collect re-entry blocked");
    }

    /// RESCUE of the whole balance of a fee-on-transfer stock, fee included, empties the Receiver without
    /// reverting and without leaving dust behind.
    function test_fail_rescue_feeOnTransferStock_wholeBalance() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        vm.prank(owner);
        registry.addFeed(address(fot), address(nvdaFeed), MAX_AGE);
        address rcv = escrow.receiverOf(rid);
        fot.mint(rcv, 100e18);
        RouteEscrow.Order memory r = _rescueOrder(0, address(fot), alice, type(uint256).max, 2e18);
        bytes memory rs = _sign(escrow, r, signerPk);
        vm.prank(relayer);
        escrow.execute(r, rs);
        assertEq(fot.balanceOf(rcv), 0);
        assertEq(fot.balanceOf(alice), 98e18 * 99 / 100);
        assertEq(fot.balanceOf(relayer), 2e18 * 99 / 100);
    }

    /// Oracle minimum at the decimal extremes the registry accepts: a 36-decimal feed on a 6-decimal stock, a
    /// 30-decimal stock on an 8-decimal feed, and the largest input the venue takes. No overflow, exact values.
    function test_fail_oracleMinimum_decimalExtremes() public {
        MockERC20 six = new MockERC20("Six", "SIX", 6);
        MockERC20 thirty = new MockERC20("Thirty", "THIRTY", 30);
        MockAggregator f36 = new MockAggregator(36, 180e36);
        vm.startPrank(owner);
        registry.addFeed(address(six), address(f36), MAX_AGE);
        registry.addFeed(address(thirty), address(nvdaFeed), MAX_AGE);
        vm.stopPrank();
        // 1 ETH at 2000 into a 180 stock: 11.111111 with 6 decimals, 11.11e30 with 30
        assertEq(escrow.oracleMinimum(address(0), address(six), 1 ether, 0), 11_111_111);
        assertEq(escrow.oracleMinimum(address(0), address(thirty), 1 ether, 0), uint256(2000e30) / 180);
        // 1 USDG (6 decimals) into the 36-decimal-feed stock
        assertEq(escrow.oracleMinimum(address(usdg), address(six), 1e6, 0), 5555);
        uint256 big = uint256(uint128(type(int128).max));
        uint256 m = escrow.oracleMinimum(address(0), address(thirty), big, 1000);
        assertEq(m, Math.mulDiv(Math.mulDiv(big, 2000e8 * 1e12, 180e8), 9000, 10_000));
    }

    /// A sequencer feed whose last status change is in the future, or that never reported, cannot open the gate.
    function test_fail_sequencerOddTimestamps_neverPass() public {
        MockAggregator seq = new MockAggregator(0, 0);
        RouteEscrow e = new RouteEscrow(address(venue), address(registry), address(usdg), address(seq));
        seq.set(0, block.timestamp + 1 hours);
        vm.expectRevert(); // arithmetic underflow, not a pass
        e.oracleMinimum(address(0), address(nvda), 1 ether, 0);
        seq.set(0, 0);
        vm.expectRevert(RouteEscrow.SequencerDown.selector);
        e.oracleMinimum(address(0), address(nvda), 1 ether, 0);
        seq.set(0, block.timestamp - 1 hours);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.SequencerGracePeriod.selector, block.timestamp - 1 hours));
        e.oracleMinimum(address(0), address(nvda), 1 ether, 0);
    }
}

/// @notice Venue-side attempts on the real StockVenue and the real v4 PoolManager.
contract A3_FailVenue is AdvVenueBase {
    uint256 internal constant AMOUNT = 10 ether;
    bytes32 internal rid;
    MockV3Pool internal attackerPool;

    function setUp() public override {
        super.setUp();
        rid = _routeId(signer, salt);
        _fund(esc, rid, address(0), AMOUNT);
    }

    function _sqrtFor(uint256 out) internal view returns (uint160) {
        return address(weth) < address(nvda) ? _sqrt(out, AMOUNT) : _sqrt(AMOUNT, out);
    }

    function _attackerPoolAt(uint256 out) internal {
        attackerPool = new MockV3Pool(address(weth), address(nvda), 100, _sqrtFor(out), 1e20);
        nvda.mint(address(attackerPool), 1_000e18);
        v3f.setPool(address(weth), address(nvda), 100, address(attackerPool));
    }

    /// The submitter picks the gas limit. Starving one candidate's quote below its need also starves the rest of
    /// the call (63/64 rule plus the 1,000,000 cap), so every gas limit either reverts or fills at the honest pool.
    function test_fail_gasStarvation_neverSkipsBestPoolAndSucceeds() public {
        _attackerPoolAt(esc.oracleMinimum(address(0), address(nvda), AMOUNT, 300) * 10_005 / 10_000);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), AMOUNT, 300);
        bytes memory data = abi.encodeCall(RouteEscrow.execute, (o, _sign(esc, o, signerPk)));
        uint256 snap = vm.snapshotState();
        (bool ok0,) = address(esc).call(data);
        assertTrue(ok0);
        uint256 honestOut = nvda.balanceOf(alice);
        vm.revertToState(snap);
        uint256 successes;
        for (uint256 g = 120_000; g < 2_400_000; g += 6_000) {
            uint256 s = vm.snapshotState();
            (bool ok,) = address(esc).call{gas: g}(data);
            if (ok) {
                ++successes;
                assertEq(nvda.balanceOf(alice), honestOut, "every success is the honest fill");
                assertEq(weth.balanceOf(address(attackerPool)), 0);
            }
            vm.revertToState(s);
        }
        assertGt(successes, 0);
        emit log_named_uint("successful gas limits, all honest", successes);
    }

    /// The lock trick of R3-01 cannot push a fill below the signed floor: with only a sub-floor pool left the
    /// call reverts and the order stays unused.
    function test_fail_lockTrick_cannotFillBelowFloor() public {
        _attackerPoolAt(esc.oracleMinimum(address(0), address(nvda), AMOUNT, 300) * 9_990 / 10_000);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), AMOUNT, 300);
        bytes memory sig = _sign(esc, o, signerPk);
        LockSteerer st = new LockSteerer(pm, esc);
        vm.expectRevert();
        st.run(o, sig, true, new address[](0));
        assertFalse(esc.isUsed(rid, 0));
    }

    /// Quote and fill cannot diverge on a genuine v4 pool inside one call: the quoted output is the paid output.
    function test_fail_quoteFillDivergence_genuineV4() public {
        uint256 minEff = esc.oracleMinimum(address(0), address(nvda), AMOUNT, 300);
        uint256 snap = vm.snapshotState();
        StockVenue.Candidate memory c = sv.bestPool(address(0), address(nvda), AMOUNT, minEff);
        vm.revertToState(snap);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), AMOUNT, 300);
        esc.execute(o, _sign(esc, o, signerPk));
        assertTrue(c.isV4);
        assertEq(nvda.balanceOf(alice), c.quotedOut);
    }

    /// v4 pools with a hook or a dynamic fee are a different PoolKey; the venue builds only hookless keys at the
    /// four static fees, so a better-priced hooked pool is never quoted. Shown by the key list itself.
    function test_fail_hookedOrDynamicFeePool_neverACandidate() public view {
        (uint24[4] memory f,) = sv.v4Pairs();
        for (uint256 i; i < 4; ++i) {
            assertTrue(f[i] <= 10_000, "static fee, no dynamic-fee flag (0x800000)");
        }
    }
}

/// @notice A stranger calling the vault from inside a PoolManager unlock: the keeper path is refused, and the
///         auction pays exactly what it pays outside.
contract UnlockedCaller is IUnlockCallback {
    IPoolManager immutable pm;
    BuybackVault immutable vault;

    constructor(IPoolManager pm_, BuybackVault v) {
        pm = pm_;
        vault = v;
    }

    uint256 public paid;

    receive() external payable {}

    function go() external {
        IERC20(vault.token()).approve(address(vault), type(uint256).max);
        pm.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        try vault.buyback(0) {
            revert("pool path open to a stranger");
        } catch {}
        (, paid) = vault.take(type(uint256).max, 0);
        return "";
    }
}

/// @notice Buyback-side attempts.
contract A3_FailVault is Test {
    uint256 constant T0 = 1_800_000_000;
    IPoolManager pm;
    AdvLP lp;
    MockERC20 proj;
    BuybackVault vault;
    PoolKey key;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address stranger = makeAddr("stranger");

    function setUp() public {
        vm.warp(T0);
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        lp = new AdvLP(pm);
        proj = new MockERC20("Project", "PROJ", 18);
        proj.mint(address(this), 1e30);
        proj.approve(address(lp), type(uint256).max);
        vm.deal(address(this), 1e24);
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, uint160(Math.sqrt(Math.mulDiv(1000, 1 << 192, 1))));
        lp.modify{value: 1e23}(key, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(1e22));
        vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(proj), key);
        vault.setKeeper(keeper);
        vm.stopPrank();
        vm.deal(address(vault), 168 ether);
        vm.prank(keeper);
        vault.buyback(0);
    }

    receive() external payable {}

    /// Exactly at the 72 h boundary: one second before the auction is closed, at the boundary the stranger takes
    /// one lot, and a keeper call in the same block records liveness and spends nothing.
    function test_fail_strangerAtSilenceBoundary_noDoubleSpend() public {
        proj.transfer(stranger, 1e24);
        vm.prank(stranger);
        proj.approve(address(vault), type(uint256).max);
        vm.warp(T0 + 72 hours - 1);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 72 hours));
        vault.take(type(uint256).max, 0);
        vm.warp(T0 + 72 hours);
        uint256 bal = address(vault).balance;
        vm.prank(stranger);
        (uint256 e1,) = vault.take(type(uint256).max, 0);
        vm.prank(keeper);
        (uint256 e2, uint256 b2) = vault.buyback(0);
        assertEq(e1, 1 ether);
        assertEq(e2 + b2, 0);
        assertEq(address(vault).balance, bal - 1 ether, "one chunk in the block");
        assertEq(vault.lastKeeperActivity(), T0 + 72 hours);
        vm.warp(T0 + 73 hours + 1);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 144 hours));
        vault.take(type(uint256).max, 0);
    }

    /// A stranger who wraps the public call in its own PoolManager unlock gains nothing: the pool path is refused
    /// and the auction pays the same as outside the unlock.
    function test_fail_strangerInsideUnlock_samePrice() public {
        vm.warp(T0 + 72 hours + 10 minutes);
        (,,,, uint256 req) = vault.auction();
        UnlockedCaller c = new UnlockedCaller(pm, vault);
        proj.transfer(address(c), 1e24);
        c.go();
        assertEq(c.paid(), req);
    }

    /// The epoch budget is fixed by the first spending call; a donation right after it does not raise the hourly
    /// chunk, and a donation before the next epoch's first call is spent only at budget / 168 per hour.
    function test_fail_epochRollover_donationCannotBreakCap() public {
        uint256 budget = vault.epochBudget();
        vm.deal(address(vault), address(vault).balance + 10_000 ether);
        vm.warp(T0 + 1 hours);
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, budget / 168, "mid-epoch donation does not raise the chunk");
        vm.warp(T0 + 7 days);
        uint256 nextBudget = address(vault).balance;
        vm.prank(keeper);
        (e,) = vault.buyback(0);
        assertEq(e, nextBudget / 168);
        assertEq(vault.epochBudget(), nextBudget);
    }
}
