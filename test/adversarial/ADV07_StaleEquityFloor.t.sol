// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {BaseTest} from "../Base.t.sol";
import {BlockableToken, MockAggregator} from "../mocks/Mocks.sol";

/// @notice ADV-07. The oracle floor trusts any answer younger than the feed's `maxAge`, and FeedRegistry allows up
///         to 3 days precisely so 24/5 equity feeds survive a weekend. During that gap the stock token keeps trading
///         on-chain, so the floor can sit far from the market. If the stock fell (or ETH rose) while the feed was
///         frozen, the floor in stock units is too low and a hijacked or sandwiched fill may legally pay
///         the user far less than the signed slippage implies.
/// @notice ADV-07 regression. A swap reads a feed no older than SWAP_MAX_AGE (26 h) whatever the registry accepts,
///         so a weekend-stale equity feed refuses the swap instead of setting a floor 10 % off the market.
contract ADV07_StaleEquityFloor is BaseTest {
    function test_ADV07_weekendStaleFeedRefusesTheSwap() public {
        BlockableToken tsla = new BlockableToken("Tesla", "TSLA");
        MockAggregator tslaFeed = new MockAggregator(8, 250e8);
        vm.prank(owner);
        registry.addFeed(address(tsla), address(tslaFeed), 3 days);

        vm.warp(T0 + 71 hours);
        ethFeed.set(2000e8, block.timestamp);
        bytes32 rid = _routeId(signer, salt);
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _order(0, 1, address(0), alice, 1 ether);
        o.tokenOut = address(tsla);
        o.maxSlippageBps = 100;
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(tsla), T0));
        escrow.execute(o, sig);
        assertEq(escrow.SWAP_MAX_AGE(), 26 hours);

        tslaFeed.set(225e8, block.timestamp); // Monday open: the feed moves, the swap runs at the market floor
        venue.setRate(address(0), escrow.oracleMinimum(address(0), address(tsla), 1 ether, 0));
        vm.prank(relayer);
        escrow.execute(o, sig);
        uint256 marketFair = uint256(2000e18) / 225;
        assertGe(tsla.balanceOf(alice) * 10_000, marketFair * 9_899, "loss within the signed 1 %");
    }
}
