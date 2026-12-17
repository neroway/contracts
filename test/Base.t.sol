// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {RouteEscrow} from "../src/RouteEscrow.sol";
import {FeedRegistry} from "../src/FeedRegistry.sol";
import {MockERC20, BlockableToken, MockAggregator, MockStockVenue} from "./mocks/Mocks.sol";

/// @notice Shared setup: an escrow wired to a mock venue and mock feeds (4663 shape), a bare escrow (42161 and
///         8453 shape), USDG with 6 decimals, two stock tokens, and signing helpers.
abstract contract BaseTest is Test {
    uint256 internal constant T0 = 1_800_000_000;

    MockERC20 internal usdg;
    BlockableToken internal nvda;
    BlockableToken internal spy;
    MockAggregator internal ethFeed;
    MockAggregator internal usdgFeed;
    MockAggregator internal nvdaFeed;
    MockAggregator internal spyFeed;
    FeedRegistry internal registry;
    MockStockVenue internal venue;
    RouteEscrow internal escrow;
    RouteEscrow internal bare;

    address internal owner = makeAddr("owner");
    address internal relayer = makeAddr("relayer");
    address internal alice = makeAddr("alice");
    uint256 internal signerPk = 0xA11CE;
    address internal signer;
    bytes32 internal salt = keccak256("route-1");

    uint32 internal constant MAX_AGE = 26 hours;

    function setUp() public virtual {
        vm.warp(T0);
        signer = vm.addr(signerPk);
        usdg = new MockERC20("Global Dollar", "USDG", 6);
        nvda = new BlockableToken("NVIDIA", "NVDA");
        spy = new BlockableToken("SPDR S&P 500", "SPY");
        ethFeed = new MockAggregator(8, 2000e8);
        usdgFeed = new MockAggregator(8, 1e8);
        nvdaFeed = new MockAggregator(8, 180e8);
        spyFeed = new MockAggregator(8, 600e8);
        registry = new FeedRegistry(owner);
        vm.startPrank(owner);
        registry.addFeed(address(0), address(ethFeed), MAX_AGE);
        registry.addFeed(address(usdg), address(usdgFeed), MAX_AGE);
        registry.addFeed(address(nvda), address(nvdaFeed), MAX_AGE);
        registry.addFeed(address(spy), address(spyFeed), MAX_AGE);
        vm.stopPrank();
        venue = new MockStockVenue(address(usdg));
        // fair: 1 ETH = 2000/180 NVDA; venue pays 0.3 % under fair
        venue.setRate(address(0), uint256(2000e18) * 997 / 1000 / 180);
        // 1 USDG (1e6 raw) = 1/180 NVDA (1e18 raw): rate per raw unit = 1e12 / 180
        venue.setRate(address(usdg), uint256(1e12) * 1e18 * 997 / 1000 / 180);
        escrow = new RouteEscrow(address(venue), address(registry), address(usdg), address(0));
        bare = new RouteEscrow(address(0), address(0), address(0), address(0));
        vm.deal(relayer, 1 ether);
    }

    // ------------------------------------------------------------------ helpers

    function _routeId(address s, bytes32 sl) internal pure returns (bytes32) {
        return keccak256(abi.encode(s, sl));
    }

    function _order(uint8 index, uint8 kind, address token, address recipient, uint256 amount)
        internal
        view
        returns (RouteEscrow.Order memory o)
    {
        o = RouteEscrow.Order({
            salt: salt,
            index: index,
            kind: kind,
            token: token,
            recipient: recipient,
            amount: amount,
            tokenOut: address(0),
            maxSlippageBps: 0,
            minOut: 0,
            notBefore: uint64(T0),
            expiry: uint64(T0 + 30 days),
            relayerFee: 0
        });
    }

    function _swapOrder(uint8 index, address tokenIn, address tokenOut, uint256 amount, uint16 slip)
        internal
        view
        returns (RouteEscrow.Order memory o)
    {
        o = _order(index, 1, tokenIn, alice, amount);
        o.tokenOut = tokenOut;
        o.maxSlippageBps = slip;
    }

    function _sign(RouteEscrow e, RouteEscrow.Order memory o, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = e.orderDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signInvalidate(RouteEscrow e, bytes32 sl, uint8[] memory idx, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = e.invalidateDigest(sl, idx);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev Funds the route's receiver and collects it.
    function _fund(RouteEscrow e, bytes32 routeId, address token, uint256 amount) internal {
        address rcv = e.receiverOf(routeId);
        if (token == address(0)) vm.deal(rcv, rcv.balance + amount);
        else MockERC20(token).mint(rcv, amount);
        address[] memory ts = new address[](token == address(0) ? 0 : 1);
        if (token != address(0)) ts[0] = token;
        e.collect(routeId, ts);
    }

    function _tokens(address a) internal pure returns (address[] memory ts) {
        ts = new address[](1);
        ts[0] = a;
    }
}
