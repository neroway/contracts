// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./A2Base.sol";

/// M-1: StockVenue picks the eligible pool with the most in-range liquidity. In-range liquidity of a fresh,
/// attacker-initialised hookless v4 pool can be inflated with a one-tick, one-sided position that never trades.
contract A2_M1VenuePoolChoice is A2Base {
    int24 constant MARKET_TICK = 29958; // 1.0001^29958 ~= 19.998 NVDA per ETH, oracle says 20
    A2V4Helper honestLp;
    A2V4Helper attacker;
    PoolKey honestKey;
    PoolKey attackKey;

    function setUp() public override {
        super.setUp();
        // Honest deep pool: fee 0.3 %, full range, ~10,000 ETH and ~200,000 NVDA.
        honestLp = new A2V4Helper(pm);
        vm.deal(address(honestLp), 20_000 ether);
        nvda.mint(address(honestLp), 400_000e18);
        honestKey = _key(address(nvda), 3000, 60);
        pm.initialize(honestKey, TickMath.getSqrtPriceAtTick(MARKET_TICK));
        honestLp.liquidity(honestKey, -887220, 887220, 4.47e22);

        attacker = new A2V4Helper(pm);
        vm.deal(address(attacker), 10 ether);
        nvda.mint(address(attacker), 100e18);
        attackKey = _key(address(nvda), 100, 1); // a standard pair nobody created yet

        _fundRouteEth(10 ether);
    }

    function _swapOrder(uint8 index, uint256 amount, uint16 slip) internal view returns (RouteEscrow.Order memory o) {
        o = _order(index, 1, address(0), amount);
        o.tokenOut = address(nvda);
        o.maxSlippageBps = slip;
    }

    /// Regression: the floor-priced attacker pool no longer takes the order; the deep pool fills it.
    function test_M1a_attackerPoolLosesToTheDeepPool() public {
        RouteEscrow.Order memory o = _swapOrder(0, 1 ether, 300);
        bytes memory sig = _signOrder(o);
        uint256 floor = escrow.oracleMinimum(address(0), address(nvda), 1 ether, 300);

        uint256 snap = vm.snapshotState();
        vm.prank(relayer);
        escrow.execute(o, sig);
        uint256 honestOut = nvda.balanceOf(user);
        vm.revertToState(snap);

        uint256 eth0 = address(attacker).balance;
        uint256 n0 = nvda.balanceOf(address(attacker));
        pm.initialize(attackKey, TickMath.getSqrtPriceAtTick(MARKET_TICK));
        attacker.liquidity(attackKey, MARKET_TICK, MARKET_TICK + 1, 1e23);
        attacker.liquidity(attackKey, 29660, 29661, 2e23);

        StockVenue.Candidate memory c = venue.bestPool(address(0), address(nvda), 1 ether, floor);
        assertEq(c.key.fee, 3000, "the deep pool wins");

        vm.prank(relayer);
        escrow.execute(o, sig);
        assertEq(nvda.balanceOf(user), honestOut, "same fill as without the attacker pool");

        attacker.liquidity(attackKey, MARKET_TICK, MARKET_TICK + 1, -1e23);
        attacker.liquidity(attackKey, 29660, 29661, -2e23);
        int256 dEth = int256(address(attacker).balance) - int256(eth0);
        int256 dNvda = int256(nvda.balanceOf(address(attacker))) - int256(n0);
        assertLe(dEth * 20 + dNvda, 1, "the attacker gains nothing");
    }

    /// Regression: a one-tick, ETH-only position no longer blocks SWAP_STOCK; every size fills via the deep pool.
    function test_M1b_oneSidedTickNoLongerBlocksSwapStock() public {
        RouteEscrow.Order memory o = _swapOrder(0, 1 ether, 300);
        bytes memory sig = _signOrder(o);
        RouteEscrow.Order memory small = _swapOrder(1, 0.01 ether, 300);
        bytes memory sigSmall = _signOrder(small);
        pm.initialize(attackKey, TickMath.getSqrtPriceAtTick(MARKET_TICK));
        attacker.liquidity(attackKey, MARKET_TICK, MARKET_TICK + 1, 1e23);

        uint256 g = gasleft();
        vm.prank(relayer);
        escrow.execute(o, sig);
        console2.log("gas for execute with the attacker pool present", g - gasleft());
        vm.prank(relayer);
        escrow.execute(small, sigSmall);
        assertTrue(escrow.isUsed(routeId, 0) && escrow.isUsed(routeId, 1));
        assertGt(nvda.balanceOf(user), 0);
    }
}
