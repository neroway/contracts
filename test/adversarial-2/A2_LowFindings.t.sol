// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./A2Base.sol";
import {BuybackVault} from "../../src/BuybackVault.sol";
import {Receiver} from "../../src/Receiver.sol";
import {Vm} from "forge-std/Vm.sol";

contract A2_LowFindings is A2Base {
    event Burned(uint256 ethIn, uint256 bought, uint256 burned);

    /// L-1 regression: a stock token paid to a Receiver leaves through a signed RESCUE, never the escrow.
    function test_L1_stockTokenAtReceiverIsRescued() public {
        address rcv = escrow.receiverOf(routeId);
        nvda.mint(rcv, 5e18);
        address[] memory list = new address[](1);
        list[0] = address(nvda);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, address(nvda)));
        escrow.collect(routeId, list);
        escrow.collect(routeId, new address[](0)); // deploys the clone
        vm.expectRevert(Receiver.NotEscrow.selector);
        Receiver(payable(rcv)).pushTo(address(nvda), relayer, 1);
        RouteEscrow.Order memory o = _order(0, 3, address(nvda), type(uint256).max);
        escrow.execute(o, _signOrder(o));
        assertEq(nvda.balanceOf(user), 5e18);
        assertEq(nvda.balanceOf(address(escrow)), 0, "ST-1 holds");
    }

    /// L-2 regression: deposits frozen by a later feed are rescued; the earlier credit stays SEND-able.
    function test_L2_feedAddedLaterDepositsAreRescued() public {
        A2Token tsla = new A2Token("TSLA", 18);
        address rcv = escrow.receiverOf(routeId);
        tsla.mint(rcv, 3e18);
        address[] memory list = new address[](1);
        list[0] = address(tsla);
        escrow.collect(routeId, list);
        A2Feed tslaFeed = new A2Feed(400e8);
        vm.prank(registryOwner);
        registry.addFeed(address(tsla), address(tslaFeed), 1 days);
        tsla.mint(rcv, 2e18);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, address(tsla)));
        escrow.collect(routeId, list);
        RouteEscrow.Order memory o = _order(0, 0, address(tsla), 3e18);
        escrow.execute(o, _signOrder(o));
        RouteEscrow.Order memory r = _order(1, 3, address(tsla), type(uint256).max);
        escrow.execute(r, _signOrder(r));
        assertEq(tsla.balanceOf(user), 5e18, "credit sent, later deposit rescued");
        assertEq(tsla.balanceOf(address(escrow)), 0);
        assertEq(tsla.balanceOf(rcv), 0);
    }

    /// L-3 regression: maxSlippageBps above 1,000 is refused, so the oracle floor always applies.
    function test_L3_fullSlippageOrderRefused() public {
        PoolKey memory k = _key(address(nvda), 500, 10);
        pm.initialize(k, TickMath.getSqrtPriceAtTick(-92110));
        A2V4Helper lp = new A2V4Helper(pm);
        vm.deal(address(lp), 100 ether);
        nvda.mint(address(lp), 1e18);
        lp.liquidity(k, -92200, -92000, 1e20);
        _fundRouteEth(1 ether);
        RouteEscrow.Order memory o = _order(0, 1, address(0), 1 ether);
        o.tokenOut = address(nvda);
        o.maxSlippageBps = 10_000;
        bytes memory sig = _signOrder(o);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadSlippage.selector, uint16(10_000)));
        escrow.execute(o, sig);
        o.maxSlippageBps = 1_000;
        sig = _signOrder(o);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.NoPool.selector, address(nvda)));
        escrow.execute(o, sig); // the only pool is far below the 10 % floor
        assertEq(nvda.balanceOf(user), 0);
    }

    /// L-4 regression: the burn still empties the vault (BB-2 as reworded), and Burned reports bought apart.
    function test_L4_burnedEventReportsBoughtApartFromDonation() public {
        A2Token tkn = new A2Token("TKN", 18);
        PoolKey memory key = _key(address(tkn), 3000, 60);
        pm.initialize(key, TickMath.getSqrtPriceAtTick(69082));
        A2V4Helper lp = new A2V4Helper(pm);
        vm.deal(address(lp), 1_000 ether);
        tkn.mint(address(lp), 1_000_000e18);
        lp.liquidity(key, -887220, 887220, 3.16e21);
        address owner = makeAddr("vaultOwner");
        BuybackVault vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(tkn), key);
        vault.setKeeper(owner);
        vm.stopPrank();
        vm.deal(address(vault), 168 ether);
        tkn.mint(address(vault), 500e18);
        vm.recordLogs();
        vm.prank(owner);
        (, uint256 burned) = vault.buyback(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 bought;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == Burned.selector) (, bought,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
        }
        assertEq(burned, bought + 500e18);
        assertEq(tkn.balanceOf(address(vault)), 0);
    }

    /// L-5 regression: setKeeper no longer counts as keeper activity, so the owner cannot hold the fallback shut.
    function test_L5_setKeeperDoesNotResetSilenceClock() public {
        A2Token tkn = new A2Token("TKN", 18);
        PoolKey memory key = _key(address(tkn), 3000, 60);
        pm.initialize(key, TickMath.getSqrtPriceAtTick(69082));
        A2V4Helper lp = new A2V4Helper(pm);
        vm.deal(address(lp), 1_000 ether);
        tkn.mint(address(lp), 1_000_000e18);
        lp.liquidity(key, -887220, 887220, 3.16e21);
        address owner = makeAddr("vaultOwner");
        address idle = makeAddr("idleKeeper");
        BuybackVault vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(tkn), key);
        vault.setKeeper(idle);
        vm.stopPrank();
        vm.deal(address(vault), 168 ether);
        vm.prank(idle);
        vault.buyback(0); // one keeper fill sets the reference, then the keeper goes idle
        uint256 t = vm.getBlockTimestamp();
        uint64 active = vault.lastKeeperActivity();
        for (uint256 i; i < 10; ++i) {
            t += 71 hours;
            vm.warp(t);
            vm.prank(owner);
            vault.setKeeper(idle);
        }
        assertEq(vault.lastKeeperActivity(), active, "owner calls are not keeper activity");
        address anyone = makeAddr("anyone");
        tkn.mint(anyone, 1e30);
        vm.startPrank(anyone);
        tkn.approve(address(vault), type(uint256).max);
        (uint256 ethIn,) = vault.take(type(uint256).max, 0);
        vm.stopPrank();
        assertGt(ethIn, 0, "the public path (the auction) is open after 72 h of keeper silence");
    }
}
