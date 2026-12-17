// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FeedRegistry} from "../src/FeedRegistry.sol";
import {MockAggregator} from "./mocks/Mocks.sol";

contract FeedRegistryTest is Test {
    FeedRegistry reg;
    MockAggregator feed;
    address owner = makeAddr("owner");
    address token = makeAddr("token");

    function setUp() public {
        reg = new FeedRegistry(owner);
        feed = new MockAggregator(8, 100e8);
    }

    function test_addFeed_setsAndEmits() public {
        vm.expectEmit(address(reg));
        emit FeedRegistry.FeedAdded(token, address(feed), 26 hours);
        vm.prank(owner);
        reg.addFeed(token, address(feed), 26 hours);
        (address agg, uint32 age) = reg.feedOf(token);
        assertEq(agg, address(feed));
        assertEq(age, 26 hours);
        assertTrue(reg.hasFeed(token));
        assertFalse(reg.hasFeed(makeAddr("other")));
    }

    function test_addFeed_ethKeyIsZeroAddress() public {
        vm.prank(owner);
        reg.addFeed(address(0), address(feed), 1 hours);
        assertTrue(reg.hasFeed(address(0)));
    }

    function test_addFeed_revert_NotOwner() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(FeedRegistry.NotOwner.selector);
        reg.addFeed(token, address(feed), 1 hours);
    }

    function test_addFeed_revert_FeedExists_neverChanges() public {
        vm.startPrank(owner);
        reg.addFeed(token, address(feed), 1 hours);
        MockAggregator other = new MockAggregator(8, 1e8);
        vm.expectRevert(abi.encodeWithSelector(FeedRegistry.FeedExists.selector, token));
        reg.addFeed(token, address(other), 2 hours);
        vm.stopPrank();
        (address agg, uint32 age) = reg.feedOf(token);
        assertEq(agg, address(feed));
        assertEq(age, 1 hours);
    }

    function test_addFeed_revert_ZeroAggregator() public {
        vm.prank(owner);
        vm.expectRevert(FeedRegistry.ZeroAggregator.selector);
        reg.addFeed(token, address(0), 1 hours);
    }

    function test_addFeed_revert_NotAContract() public {
        address eoa = makeAddr("eoa");
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(FeedRegistry.NotAContract.selector, eoa));
        reg.addFeed(token, eoa, 1 hours);
    }

    function test_addFeed_revert_BadMaxAge() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(FeedRegistry.BadMaxAge.selector, uint32(0)));
        reg.addFeed(token, address(feed), 0);
        uint32 tooOld = reg.MAX_FEED_AGE() + 1;
        vm.expectRevert(abi.encodeWithSelector(FeedRegistry.BadMaxAge.selector, tooOld));
        reg.addFeed(token, address(feed), tooOld);
        reg.addFeed(token, address(feed), reg.MAX_FEED_AGE());
        vm.stopPrank();
    }

    function test_addFeed_revert_BadDecimals() public {
        MockAggregator zero = new MockAggregator(0, 1);
        MockAggregator big = new MockAggregator(37, 1);
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(FeedRegistry.BadDecimals.selector, uint8(0)));
        reg.addFeed(token, address(zero), 1 hours);
        vm.expectRevert(abi.encodeWithSelector(FeedRegistry.BadDecimals.selector, uint8(37)));
        reg.addFeed(token, address(big), 1 hours);
        vm.stopPrank();
    }

    function test_renounce_endsAllAdds() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(FeedRegistry.NotOwner.selector);
        reg.renounceOwnership();
        vm.prank(owner);
        reg.renounceOwnership();
        assertEq(reg.owner(), address(0));
        vm.prank(owner);
        vm.expectRevert(FeedRegistry.NotOwner.selector);
        reg.addFeed(token, address(feed), 1 hours);
    }

    function testFuzz_feedNeverChanges(address caller, address agg2, uint32 age2) public {
        vm.prank(owner);
        reg.addFeed(token, address(feed), 1 hours);
        vm.prank(caller);
        (bool ok,) = address(reg).call(abi.encodeCall(FeedRegistry.addFeed, (token, agg2, age2)));
        assertFalse(ok);
        (address agg, uint32 age) = reg.feedOf(token);
        assertEq(agg, address(feed));
        assertEq(age, 1 hours);
    }
}
