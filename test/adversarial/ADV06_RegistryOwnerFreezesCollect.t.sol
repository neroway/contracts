// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {BaseTest} from "../Base.t.sol";
import {MockERC20, MockAggregator} from "../mocks/Mocks.sol";

/// @notice ADV-06. "Add-only" FeedRegistry still gives its owner a freeze power over the escrow: adding a feed for
///         any token other than ETH and USDG turns that token into a "stock" for `_isStock`, after which every
///         Receiver holding it can never be collected. Credited balances stay spendable; uncollected ones lock.
/// @notice ADV-06 regression. A feed added later still refuses collect for that token (ST-1 keeps the stock set
///         defined by the registry at call time), but the deposits it freezes leave through a signed RESCUE.
contract ADV06_RegistryOwnerFreezesCollect is BaseTest {
    function test_ADV06_depositsFrozenByALaterFeedAreRescued() public {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        bytes32 rid = _routeId(signer, salt);
        address rcv = escrow.receiverOf(rid);
        usdc.mint(rcv, 1_000e6);
        escrow.collect(rid, _tokens(address(usdc)));
        usdc.mint(rcv, 500e6);
        MockAggregator anyFeed = new MockAggregator(8, 1e8);
        vm.prank(owner);
        registry.addFeed(address(usdc), address(anyFeed), MAX_AGE);
        vm.prank(owner);
        registry.renounceOwnership();
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, address(usdc)));
        escrow.collect(rid, _tokens(address(usdc)));

        RouteEscrow.Order memory r = _order(0, 3, address(usdc), alice, type(uint256).max);
        escrow.execute(r, _sign(escrow, r, signerPk));
        assertEq(usdc.balanceOf(alice), 500e6, "the frozen deposit is rescued");
        RouteEscrow.Order memory s = _order(1, 0, address(usdc), alice, 1_000e6);
        escrow.execute(s, _sign(escrow, s, signerPk));
        assertEq(usdc.balanceOf(alice), 1_500e6, "the credited balance stays spendable");
    }
}
