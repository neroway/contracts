// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RouteEscrow} from "../src/RouteEscrow.sol";
import {FeedRegistry} from "../src/FeedRegistry.sol";
import {MockERC20, MockAggregator} from "./mocks/Mocks.sol";
import {BaseTest} from "./Base.t.sol";

/// @notice Behaviour added after the adversarial reviews: RESCUE, whole-balance orders only for SWEEP and RESCUE,
///         Receiver recipients refused for stock outputs, the swap max age, the sequencer check and the slippage cap.
contract RouteEscrowFixesTest is BaseTest {
    bytes32 rid;

    function setUp() public override {
        super.setUp();
        rid = _routeId(signer, salt);
    }

    function _rescueOrder(uint8 index, address token, address to, uint256 amount, uint256 fee)
        internal
        view
        returns (RouteEscrow.Order memory o)
    {
        o = _order(index, 3, token, to, amount);
        o.relayerFee = fee;
    }

    // ================================================================== RESCUE

    function test_rescue_movesStockFromReceiverStraightToRecipient() public {
        address rc = escrow.receiverOf(rid);
        nvda.mint(rc, 5e18);
        _fund(escrow, rid, address(0), 1 ether); // deploys the receiver, credits ETH
        RouteEscrow.Order memory o = _rescueOrder(7, address(nvda), alice, type(uint256).max, 0.1e18);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sig);
        assertEq(nvda.balanceOf(alice), 4.9e18);
        assertEq(nvda.balanceOf(relayer), 0.1e18);
        assertEq(nvda.balanceOf(rc), 0);
        assertEq(nvda.balanceOf(address(escrow)), 0, "ST-1: the escrow never held it");
        assertEq(escrow.balanceOf(rid, address(nvda)), 0);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether, "no route balance moved");
        assertTrue(escrow.isUsed(rid, 7));
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, rid, uint8(7)));
        escrow.execute(o, sig);
    }

    function test_rescue_deploysReceiverWhenAbsent() public {
        address rc = escrow.receiverOf(rid);
        nvda.mint(rc, 3e18);
        assertEq(rc.code.length, 0);
        RouteEscrow.Order memory o = _rescueOrder(0, address(nvda), alice, 2e18, 0);
        escrow.execute(o, _sign(escrow, o, signerPk));
        assertGt(rc.code.length, 0);
        assertEq(nvda.balanceOf(alice), 2e18);
        assertEq(nvda.balanceOf(rc), 1e18);
    }

    function test_rescue_revert_NotRescuable_forCollectableTokens() public {
        address rc = escrow.receiverOf(rid);
        usdg.mint(rc, 10e6);
        vm.deal(rc, 1 ether);
        MockERC20 tkn = new MockERC20("Token", "TKN", 18);
        tkn.mint(rc, 1e18);
        address[3] memory ts = [address(usdg), address(0), address(tkn)];
        for (uint256 i; i < 3; ++i) {
            RouteEscrow.Order memory o = _rescueOrder(uint8(i), ts[i], alice, 1, 0);
            bytes memory sig = _sign(escrow, o, signerPk);
            vm.expectRevert(abi.encodeWithSelector(RouteEscrow.NotRescuable.selector, ts[i]));
            escrow.execute(o, sig);
        }
        // the bare escrow (no registry) has nothing collect refuses, so nothing to rescue
        RouteEscrow.Order memory b = _rescueOrder(0, address(nvda), alice, 1, 0);
        bytes memory bsig = _sign(bare, b, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.NotRescuable.selector, address(nvda)));
        bare.execute(b, bsig);
    }

    function test_rescue_revert_amounts() public {
        address rc = escrow.receiverOf(rid);
        nvda.mint(rc, 1e18);
        RouteEscrow.Order memory o = _rescueOrder(0, address(nvda), alice, 1e18, 1);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.InsufficientBalance.selector, 1e18, 1e18, 1));
        escrow.execute(o, sig);
        o = _rescueOrder(0, address(nvda), alice, type(uint256).max, 1e18);
        sig = _sign(escrow, o, signerPk);
        vm.expectRevert(RouteEscrow.ZeroAmount.selector);
        escrow.execute(o, sig);
        o = _rescueOrder(0, address(nvda), alice, 1, 2e18);
        sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.InsufficientBalance.selector, 1e18, 1, 2e18));
        escrow.execute(o, sig);
        assertFalse(escrow.isUsed(rid, 0), "failed rescue leaves the index usable");
    }

    function test_rescue_feedAddedLater_unfreezesNewDeposits() public {
        MockERC20 wrapped = new MockERC20("Wrapped", "WRP", 18);
        address rc = escrow.receiverOf(rid);
        wrapped.mint(rc, 1e18);
        escrow.collect(rid, _tokens(address(wrapped)));
        assertEq(escrow.balanceOf(rid, address(wrapped)), 1e18);
        MockAggregator f = new MockAggregator(8, 1e8);
        vm.prank(owner);
        registry.addFeed(address(wrapped), address(f), MAX_AGE);
        wrapped.mint(rc, 2e18);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, address(wrapped)));
        escrow.collect(rid, _tokens(address(wrapped)));
        RouteEscrow.Order memory o = _rescueOrder(0, address(wrapped), alice, type(uint256).max, 0);
        escrow.execute(o, _sign(escrow, o, signerPk));
        assertEq(wrapped.balanceOf(alice), 2e18, "the stuck deposit leaves through RESCUE");
        // the balance credited before the feed stays spendable by SEND
        RouteEscrow.Order memory s = _order(1, 0, address(wrapped), alice, 1e18);
        escrow.execute(s, _sign(escrow, s, signerPk));
        assertEq(wrapped.balanceOf(alice), 3e18);
    }

    // ================================================================== Receiver recipients

    function test_receiverCodehash_matchesDeployedClone() public {
        _fund(escrow, rid, address(0), 1);
        assertEq(escrow.receiverOf(rid).codehash, escrow.receiverCodehash());
    }

    function test_swapAndRescue_revert_toDeployedReceiver_sendStillAllowed() public {
        bytes32 other = _routeId(vm.addr(0xB0B), keccak256("other"));
        _fund(escrow, other, address(0), 1); // deploys the other route's receiver
        address otherRc = escrow.receiverOf(other);
        _fund(escrow, rid, address(0), 2 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 300);
        o.recipient = otherRc;
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadRecipient.selector, otherRc));
        escrow.execute(o, sig);
        nvda.mint(escrow.receiverOf(rid), 1e18);
        RouteEscrow.Order memory r = _rescueOrder(1, address(nvda), otherRc, 1e18, 0);
        sig = _sign(escrow, r, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadRecipient.selector, otherRc));
        escrow.execute(r, sig);
        // ETH from route to route is still a plain SEND
        RouteEscrow.Order memory s = _order(2, 0, address(0), otherRc, 0.5 ether);
        escrow.execute(s, _sign(escrow, s, signerPk));
        assertEq(otherRc.balance, 0.5 ether);
    }

    // ================================================================== whole balance

    function test_execute_revert_WholeBalanceNotAllowed_forSendAndSwap() public {
        _fund(escrow, rid, address(0), 2 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, type(uint256).max);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.WholeBalanceNotAllowed.selector, uint8(0)));
        escrow.execute(o, sig);
        o = _swapOrder(1, address(0), address(nvda), type(uint256).max, 300);
        sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.WholeBalanceNotAllowed.selector, uint8(1)));
        escrow.execute(o, sig);
        o = _order(255, 2, address(0), alice, type(uint256).max);
        escrow.execute(o, _sign(escrow, o, signerPk));
        assertEq(alice.balance, 2 ether, "SWEEP still takes the whole balance");
    }

    // ================================================================== oracle

    function test_swap_feedOlderThanSwapMaxAge_refusedEvenIfRegistryAllowsMore() public {
        // a registry that accepts 3 days for a new stock feed
        MockERC20 qqq = new MockERC20("QQQ", "QQQ", 18);
        MockAggregator qf = new MockAggregator(8, 500e8);
        vm.prank(owner);
        registry.addFeed(address(qqq), address(qf), 3 days);
        venue.setRate(address(0), 4e18);
        qqq.mint(address(venue), 1e24);
        _fund(escrow, rid, address(0), 2 ether);
        uint256 stale = T0 - 27 hours;
        qf.set(500e8, stale);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(qqq), 1 ether, 300);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(qqq), stale));
        escrow.execute(o, sig);
        qf.set(500e8, T0 - 25 hours);
        escrow.execute(o, sig);
        assertGt(qqq.balanceOf(alice), 0);
    }

    function test_sequencer_downOrInGrace_refusesSwaps() public {
        MockAggregator seq = new MockAggregator(0, 0);
        RouteEscrow e = new RouteEscrow(address(venue), address(registry), address(usdg), address(seq));
        assertEq(e.sequencerUptimeFeed(), address(seq));
        _fund(e, rid, address(0), 3 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 300);
        bytes memory sig = _sign(e, o, signerPk);
        // down
        seq.set(1, T0 - 2 hours);
        vm.expectRevert(RouteEscrow.SequencerDown.selector);
        e.execute(o, sig);
        vm.expectRevert(RouteEscrow.SequencerDown.selector);
        e.oracleMinimum(address(0), address(nvda), 1 ether, 300);
        // up again 30 minutes ago: inside the grace period
        seq.set(0, T0 - 30 minutes);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.SequencerGracePeriod.selector, T0 - 30 minutes));
        e.execute(o, sig);
        // an uninitialised round
        seq.set(0, 0);
        vm.expectRevert(RouteEscrow.SequencerDown.selector);
        e.execute(o, sig);
        // up for two hours
        seq.set(0, T0 - 2 hours);
        e.execute(o, sig);
        assertGt(nvda.balanceOf(alice), 0);
        // SEND and SWEEP never read the sequencer feed
        seq.set(1, T0);
        RouteEscrow.Order memory s = _order(1, 0, address(0), alice, 1 ether);
        e.execute(s, _sign(e, s, signerPk));
        assertEq(alice.balance, 1 ether);
    }

    function test_constructor_revert_sequencerWithoutVenue() public {
        MockAggregator seq = new MockAggregator(0, 0);
        vm.expectRevert(RouteEscrow.BadConfig.selector);
        new RouteEscrow(address(0), address(0), address(0), address(seq));
    }

    function test_slippageCap_allowsTenPercent() public {
        uint256 at = escrow.oracleMinimum(address(0), address(nvda), 1 ether, 1_000);
        uint256 fair = escrow.oracleMinimum(address(0), address(nvda), 1 ether, 0);
        assertEq(at, fair * 9 / 10);
    }
}
