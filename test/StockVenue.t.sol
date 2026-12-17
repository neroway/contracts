// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {StockVenue} from "../src/StockVenue.sol";
import {RouteEscrow} from "../src/RouteEscrow.sol";
import {FeedRegistry} from "../src/FeedRegistry.sol";
import {MockERC20, BlockableToken, FeeOnTransferToken, MockAggregator} from "./mocks/Mocks.sol";
import {MockWETH, MockV3Factory, MockV3Pool} from "./utils/MockV3.sol";
import {V4Helper} from "./utils/V4Helper.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {LockableV3Pool, UninitialisedV3Pool} from "./adversarial-3/A3_Utils.sol";

/// @dev Calls `bestPool` from inside a PoolManager unlock or a v3 flash, as an R3-01 submitter would.
contract LockedContextCaller is IUnlockCallback {
    IPoolManager immutable pm;
    StockVenue immutable venue;
    address tout;

    constructor(IPoolManager pm_, StockVenue v) {
        pm = pm_;
        venue = v;
    }

    function inUnlock(address tokenOut) external {
        tout = tokenOut;
        pm.unlock("");
    }

    function inFlash(LockableV3Pool pool, address tokenOut) external {
        tout = tokenOut;
        pool.flash(address(this), 0, 0, "");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        venue.bestPool(address(0), tout, 1 ether, 0);
        return "";
    }

    function uniswapV3FlashCallback(uint256, uint256, bytes calldata) external {
        venue.bestPool(address(0), tout, 1 ether, 0);
    }
}

/// @dev Shared local Uniswap setup: a mock v3 factory and the real v4 PoolManager (compiled from v4-core).
abstract contract VenueBase is Test {
    MockWETH weth;
    MockERC20 usdg;
    BlockableToken nvda;
    MockV3Factory v3f;
    IPoolManager pm;
    V4Helper helper;
    StockVenue venue;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    // value equality used for every pool: 1 ETH = 2000 USDG, 1 NVDA = 180 USDG
    uint256 constant NVDA_PER_ETH_E18 = uint256(2000e18) / 180;

    function setUp() public virtual {
        weth = new MockWETH();
        usdg = new MockERC20("Global Dollar", "USDG", 6);
        nvda = new BlockableToken("NVIDIA", "NVDA");
        v3f = new MockV3Factory();
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        helper = new V4Helper(pm);
        venue = new StockVenue(address(v3f), address(pm), address(weth), address(usdg));
        nvda.mint(address(this), 1e30);
        usdg.mint(address(this), 1e30);
        nvda.approve(address(helper), type(uint256).max);
        usdg.approve(address(helper), type(uint256).max);
        vm.deal(address(this), 1e24);
        weth.deposit{value: 1e23}();
        weth.approve(address(helper), type(uint256).max);
    }

    /// @dev sqrtPriceX96 for a pool of (a, b) where `amtA` of a is worth `amtB` of b.
    function _sqrt(address a, address b, uint256 amtA, uint256 amtB) internal view returns (uint160) {
        return a < b ? helper.sqrtPriceX96(amtB, amtA) : helper.sqrtPriceX96(amtA, amtB);
    }

    function _key(address a, address b, uint24 fee, int24 spacing) internal pure returns (PoolKey memory) {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        return PoolKey(Currency.wrap(c0), Currency.wrap(c1), fee, spacing, IHooks(address(0)));
    }

    function _v4Pool(address a, address b, uint256 amtA, uint256 amtB, uint24 fee, int24 spacing, uint256 liq)
        internal
        returns (PoolKey memory key)
    {
        key = _key(a, b, fee, spacing);
        pm.initialize(key, _sqrt(a, b, amtA, amtB));
        helper.addFullRange{value: a == address(0) || b == address(0) ? 1e23 : 0}(key, liq);
    }

    function _v3Pool(address a, address b, uint256 amtA, uint256 amtB, uint24 fee, uint128 liq)
        internal
        returns (MockV3Pool pool)
    {
        pool = new MockV3Pool(a, b, fee, _sqrt(a, b, amtA, amtB), liq);
        v3f.setPool(a, b, fee, address(pool));
        nvda.mint(address(pool), 1e27);
        usdg.mint(address(pool), 1e27);
    }

    function _assertVenueEmpty() internal view {
        assertEq(address(venue).balance, 0, "venue ETH");
        assertEq(weth.balanceOf(address(venue)), 0, "venue WETH");
        assertEq(usdg.balanceOf(address(venue)), 0, "venue USDG");
        assertEq(nvda.balanceOf(address(venue)), 0, "venue NVDA");
    }

    receive() external payable {}
}

contract StockVenueTest is VenueBase {
    // ================================================================== v3

    function test_v3_ethIn() public {
        MockV3Pool pool = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 1e20);
        uint256 out = venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
        assertEq(nvda.balanceOf(alice), out);
        assertApproxEqRel(out, NVDA_PER_ETH_E18 * 997 / 1000, 1e14);
        assertEq(weth.balanceOf(address(pool)), 1 ether);
        _assertVenueEmpty();
    }

    function test_v3_usdgIn() public {
        _v3Pool(address(usdg), address(nvda), 180e6, 1e18, 500, 1e20);
        usdg.approve(address(venue), 360e6);
        uint256 out = venue.swap(address(usdg), address(nvda), 360e6, 1.98 ether, alice);
        assertApproxEqRel(out, 2 ether * 9995 / 10_000, 1e14);
        assertEq(usdg.allowance(address(this), address(venue)), 0);
        _assertVenueEmpty();
    }

    function test_v3_partialFillPool_isSkipped() public {
        MockV3Pool pool = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 1e20);
        pool.setPartial(true);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.NoPool.selector, address(nvda)));
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
        // with a healthy pool next to it, the healthy one fills
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 60, 1e21);
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
        assertGt(nvda.balanceOf(alice), 0);
        assertEq(weth.balanceOf(address(pool)), 0, "partial pool not used");
    }

    /// @dev A pool that fills differently than it quoted still hits the venue's own checks.
    function test_v3_revert_PartialFill() public {
        MockV3Pool pool = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 1e20);
        pool.setDivergent(true, false);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.PartialFill.selector, 0.5 ether, 1 ether));
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
    }
    function test_v3_poolBelowMinimumAfterFee_isSkipped() public {
        _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 10_000, 1e20);
        uint256 minOut = NVDA_PER_ETH_E18 * 995 / 1000; // spot clears it, the 1 % fee does not
        vm.expectRevert(abi.encodeWithSelector(StockVenue.NoPool.selector, address(nvda)));
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, minOut, alice);
    }

    function test_v3_revert_BelowMinimum_whenFillDivergesFromQuote() public {
        MockV3Pool pool = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 1e20);
        uint256 minOut = NVDA_PER_ETH_E18 * 99 / 100;
        pool.setDivergent(false, true); // pays 10 % less than it quoted
        uint256 quoted = NVDA_PER_ETH_E18 * 997 / 1000;
        vm.expectPartialRevert(StockVenue.BelowMinimum.selector);
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, minOut, alice);
        assertLt(quoted * 90 / 100, minOut);
    }
    function test_v3_callback_revert_NotPool() public {
        vm.expectRevert(StockVenue.NotPool.selector);
        venue.uniswapV3SwapCallback(1, -1, "");
        // a pool that is not the active one is refused as well
        MockV3Pool pool = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 1e20);
        vm.prank(address(pool));
        vm.expectRevert(StockVenue.NotPool.selector);
        venue.uniswapV3SwapCallback(1, -1, "");
    }

    // ================================================================== v4

    function test_v4_nativeEthIn() public {
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 60, 1e21);
        uint256 out = venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 10 ether, alice);
        assertEq(nvda.balanceOf(alice), out);
        assertGt(out, 10.9 ether);
        assertLt(out, NVDA_PER_ETH_E18);
        _assertVenueEmpty();
    }

    function test_v4_wethSideWithEthIn() public {
        _v4Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 500, 10, 1e21);
        uint256 out = venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 10 ether, alice);
        assertGt(out, 11 ether);
        _assertVenueEmpty();
    }

    function test_v4_usdgIn() public {
        _v4Pool(address(usdg), address(nvda), 180e6, 1e18, 100, 1, 1e18);
        usdg.approve(address(venue), 900e6);
        uint256 out = venue.swap(address(usdg), address(nvda), 900e6, 4.9 ether, alice);
        assertApproxEqRel(out, 5 ether, 2e15);
        _assertVenueEmpty();
    }

    function test_v4_narrowPoolThatWouldFillPartially_isSkipped() public {
        PoolKey memory key = _key(address(0), address(nvda), 3000, 60);
        uint160 sqrtP = _sqrt(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18);
        pm.initialize(key, sqrtP);
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtP);
        int24 lo = (tick / 60 - 1) * 60;
        int24 hi = (tick / 60 + 2) * 60;
        helper.addRange{value: 1e22}(key, lo, hi, 1e15);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.NoPool.selector, address(nvda)));
        venue.swap{value: 100 ether}(address(0), address(nvda), 100 ether, 0, alice);
    }
    function test_v4_blockedRecipientReverts() public {
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 60, 1e21);
        nvda.setBlocked(alice, true);
        vm.expectRevert();
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
        _assertVenueEmpty();
    }

    function test_unlockCallback_revert_NotManager() public {
        vm.expectRevert(StockVenue.NotManager.selector);
        venue.unlockCallback("");
    }

    // ================================================================== pool choice

    function test_bestPool_picksBestOutput() public {
        // a 1 % v3 pool and a 0.05 % v4 pool at the same price: the v4 pool pays more
        MockV3Pool v3 = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 10_000, 1e30);
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 500, 10, 1e22);
        StockVenue.Candidate memory c = venue.bestPool(address(0), address(nvda), 1 ether, 0);
        assertTrue(c.found && c.isV4, "better-paying v4 chosen");
        uint256 out = venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
        assertEq(out, c.quotedOut, "fill equals the quote");
        // move the v3 pool 2 % in the buyer's favour: now it pays more and wins
        uint160 better = _sqrt(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18 * 102 / 100);
        v3.setState(better, 1e20);
        c = venue.bestPool(address(0), address(nvda), 1 ether, 0);
        assertTrue(c.found && !c.isV4, "better-paying v3 chosen");
        assertEq(c.v3Pool, address(v3));
        out = venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, bob);
        assertEq(out, c.quotedOut);
        assertEq(weth.balanceOf(address(v3)), 1 ether, "v3 used");
    }

    function test_bestPool_picksBestV3Pool() public {
        // two v3 pools qualify: the 0.05 % one at the fair price comes first in fee order, the 0.3 % one pays 2 % more
        _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18, 500, 1e30);
        MockV3Pool better = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18 * 102 / 100, 3000, 1e30);
        StockVenue.Candidate memory c = venue.bestPool(address(0), address(nvda), 1 ether, 0);
        assertTrue(c.found && !c.isV4);
        assertEq(c.v3Pool, address(better), "the better-paying pool wins, not the first one");
        uint256 out = venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
        assertEq(out, c.quotedOut);
    }

    function test_priceLimit_bounds() public view {
        uint160 lo = TickMath.MIN_SQRT_PRICE + 1;
        uint160 hi = TickMath.MAX_SQRT_PRICE - 1;
        assertEq(venue.priceLimit(true, 1e18, 0), lo);
        assertEq(venue.priceLimit(false, 1e18, 0), hi);
        // equal amounts: price 1, sqrt price 2^96
        assertEq(venue.priceLimit(true, 1e18, 1e18), uint160(1 << 96));
        assertEq(venue.priceLimit(false, 1e18, 1e18), uint160(1 << 96));
        // 4 out per in, zeroForOne: price 4, sqrt 2
        assertEq(venue.priceLimit(true, 1e18, 4e18), uint160(2 << 96));
        // oneForZero: price at most in/out = 1/4, sqrt 1/2
        assertEq(venue.priceLimit(false, 1e18, 4e18), uint160(1 << 95));
        // ratios beyond 2^64 clamp to the end of the range
        assertEq(venue.priceLimit(true, 1, type(uint128).max), hi);
    }
    function test_bestPool_revert_LockedContext_insideUnlock() public {
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 60, 1e21);
        LockedContextCaller c = new LockedContextCaller(pm, venue);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.LockedContext.selector, address(0)));
        c.inUnlock(address(nvda));
    }

    function test_bestPool_revert_LockedContext_lockedV3Pool() public {
        LockableV3Pool p = new LockableV3Pool(address(weth), address(nvda), 500, _sqrt(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18), 1e24);
        v3f.setPool(address(weth), address(nvda), 500, address(p));
        LockedContextCaller c = new LockedContextCaller(pm, venue);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.LockedContext.selector, address(p)));
        c.inFlash(p, address(nvda));
    }

    function test_bestPool_skipsUninitialisedV3Pool() public {
        UninitialisedV3Pool raw = new UninitialisedV3Pool();
        v3f.setPool(address(weth), address(nvda), 100, address(raw));
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 60, 1e21);
        StockVenue.Candidate memory c = venue.bestPool(address(0), address(nvda), 1 ether, 0);
        assertTrue(c.found && c.isV4, "the uninitialised pool neither blocks nor wins");
    }

    function test_bestPool_candidatePastTheLimit_isNotQuoted() public {
        // both pools pay 40 % below fair; the order's floor is 2 % below fair: neither is quoted
        MockV3Pool v3 = _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18 * 60 / 100, 500, 1e30);
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18 * 60 / 100, 3000, 60, 1e21);
        uint256 minOut = NVDA_PER_ETH_E18 * 98 / 100;
        vm.expectCall(address(v3), abi.encodeWithSelector(MockV3Pool.swap.selector), 0);
        vm.expectCall(address(pm), abi.encodeWithSelector(IPoolManager.unlock.selector), 0);
        StockVenue.Candidate memory c = venue.bestPool(address(0), address(nvda), 1 ether, minOut);
        assertFalse(c.found);
    }

    function test_bestPool_skipsOffPricePool() public {
        // a very deep v3 pool parked 40 % above fair, and a fair v4 pool
        _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18 * 60 / 100, 500, 1e30);
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 60, 1e21);
        uint256 minOut = NVDA_PER_ETH_E18 * 98 / 100;
        StockVenue.Candidate memory c = venue.bestPool(address(0), address(nvda), 1 ether, minOut);
        assertTrue(c.found && c.isV4, "off-price pool skipped");
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, minOut, alice);
        assertGe(nvda.balanceOf(alice), minOut);
    }

    function test_swap_revert_NoPool() public {
        vm.expectRevert(abi.encodeWithSelector(StockVenue.NoPool.selector, address(nvda)));
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, 0, alice);
        // only an off-price pool exists
        _v3Pool(address(weth), address(nvda), 1e18, NVDA_PER_ETH_E18 / 2, 500, 1e30);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.NoPool.selector, address(nvda)));
        venue.swap{value: 1 ether}(address(0), address(nvda), 1 ether, NVDA_PER_ETH_E18 * 9 / 10, alice);
    }

    function test_swap_revert_inputChecks() public {
        vm.expectRevert(StockVenue.ZeroAmount.selector);
        venue.swap(address(0), address(nvda), 0, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.BadRecipient.selector, address(0)));
        venue.swap{value: 1}(address(0), address(nvda), 1, 0, address(0));
        vm.expectRevert(abi.encodeWithSelector(StockVenue.BadRecipient.selector, address(venue)));
        venue.swap{value: 1}(address(0), address(nvda), 1, 0, address(venue));
        uint256 tooLarge = venue.MAX_AMOUNT_IN() + 1;
        vm.expectRevert(StockVenue.AmountTooLarge.selector);
        venue.swap(address(usdg), address(nvda), tooLarge, 0, alice);
        vm.expectRevert(StockVenue.BadValue.selector);
        venue.swap{value: 2}(address(0), address(nvda), 1, 0, alice);
        vm.expectRevert(StockVenue.BadValue.selector);
        venue.swap{value: 1}(address(usdg), address(nvda), 1, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.BadTokenIn.selector, address(nvda)));
        venue.swap(address(nvda), address(usdg), 1, 0, alice);
    }

    function test_receive_rejectsEth() public {
        (bool ok, bytes memory ret) = address(venue).call{value: 1}("");
        assertFalse(ok);
        assertEq(bytes4(ret), StockVenue.BadValue.selector);
    }

    function test_swap_revert_InputMismatch() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        StockVenue v = new StockVenue(address(v3f), address(pm), address(weth), address(fot));
        fot.mint(address(this), 100 ether);
        fot.approve(address(v), 100 ether);
        vm.expectRevert(StockVenue.InputMismatch.selector);
        v.swap(address(fot), address(nvda), 100 ether, 0, alice);
    }

    function test_spotOut_math() public view {
        uint160 one = uint160(1 << 96);
        assertEq(venue.spotOut(one, true, 123), 123);
        assertEq(venue.spotOut(one, false, 123), 123);
        uint160 two = uint160(2 << 96); // price 4
        assertEq(venue.spotOut(two, true, 100), 400);
        assertEq(venue.spotOut(two, false, 400), 100);
        assertEq(venue.spotOut(0, true, 100), 0);
    }

    function test_candidateLists() public view {
        uint24[4] memory f = venue.v3Fees();
        assertEq(f[0], 100);
        assertEq(f[3], 10_000);
        (uint24[4] memory vf, int24[4] memory vs) = venue.v4Pairs();
        assertEq(vf[2], 3000);
        assertEq(vs[2], 60);
        assertEq(vs[3], 200);
    }
}

/// @notice The escrow with the real StockVenue on local pools: SWAP_STOCK end to end.
contract EscrowWithVenueTest is VenueBase {
    FeedRegistry registry;
    RouteEscrow escrow;
    MockAggregator ethFeed;
    uint256 pk = 0xA11CE;
    bytes32 salt = keccak256("s");

    function setUp() public override {
        super.setUp();
        registry = new FeedRegistry(address(this));
        ethFeed = new MockAggregator(8, 2000e8);
        registry.addFeed(address(0), address(ethFeed), 26 hours);
        registry.addFeed(address(usdg), address(new MockAggregator(8, 1e8)), 26 hours);
        registry.addFeed(address(nvda), address(new MockAggregator(8, 180e8)), 26 hours);
        escrow = new RouteEscrow(address(venue), address(registry), address(usdg), address(0));
        _v4Pool(address(0), address(nvda), 1e18, NVDA_PER_ETH_E18, 3000, 60, 1e21);
        _v4Pool(address(usdg), address(nvda), 180e6, 1e18, 500, 10, 1e18);
    }

    function _signed(RouteEscrow.Order memory o) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, escrow.orderDigest(o));
        return abi.encodePacked(r, s, v);
    }

    function _swapOrder(uint8 idx, address tin, uint256 amount, uint16 slip) internal view returns (RouteEscrow.Order memory) {
        return RouteEscrow.Order({
            salt: salt,
            index: idx,
            kind: 1,
            token: tin,
            recipient: alice,
            amount: amount,
            tokenOut: address(nvda),
            maxSlippageBps: slip,
            minOut: 0,
            notBefore: 0,
            expiry: uint64(block.timestamp + 1 days),
            relayerFee: 0
        });
    }

    function test_escrow_ethToNvda_realVenue() public {
        bytes32 rid = keccak256(abi.encode(vm.addr(pk), salt));
        vm.deal(escrow.receiverOf(rid), 5 ether);
        escrow.collect(rid, new address[](0));
        RouteEscrow.Order memory o = _swapOrder(0, address(0), 1 ether, 100);
        escrow.execute(o, _signed(o));
        uint256 minEff = escrow.oracleMinimum(address(0), address(nvda), 1 ether, 100);
        assertGe(nvda.balanceOf(alice), minEff, "ST-2");
        assertEq(nvda.balanceOf(address(escrow)), 0, "ST-1");
        assertEq(escrow.balanceOf(rid, address(0)), 4 ether);
        _assertVenueEmpty();
    }

    function test_escrow_usdgToNvda_realVenue() public {
        bytes32 rid = keccak256(abi.encode(vm.addr(pk), salt));
        usdg.mint(escrow.receiverOf(rid), 1000e6);
        address[] memory ts = new address[](1);
        ts[0] = address(usdg);
        escrow.collect(rid, ts);
        RouteEscrow.Order memory o = _swapOrder(0, address(usdg), 360e6, 100);
        escrow.execute(o, _signed(o));
        assertGe(nvda.balanceOf(alice), escrow.oracleMinimum(address(usdg), address(nvda), 360e6, 100));
        assertEq(usdg.balanceOf(address(escrow)), 640e6);
        assertEq(usdg.allowance(address(escrow), address(venue)), 0);
        _assertVenueEmpty();
    }

    function test_escrow_oracleRejectsPoolPriceWorseThanFeed() public {
        bytes32 rid = keccak256(abi.encode(vm.addr(pk), salt));
        vm.deal(escrow.receiverOf(rid), 5 ether);
        escrow.collect(rid, new address[](0));
        // the feed now says ETH is worth 10 % more than the pool pays: 1 % slippage cannot be met
        ethFeed.set(2200e8, block.timestamp);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), 1 ether, 100);
        bytes memory sig = _signed(o);
        vm.expectRevert();
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(0)), 5 ether);
    }
}
