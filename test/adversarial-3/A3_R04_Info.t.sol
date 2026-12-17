// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {Receiver} from "../../src/Receiver.sol";
import {BuybackVault} from "../../src/BuybackVault.sol";
import {BaseTest} from "../Base.t.sol";
import {AdvLP} from "../adversarial/AdvUtils.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import "../utils/PoolManagerArtifact.sol";

/// @notice Info items of an earlier review, as regression tests.
contract A3_R04_InfoEscrow is BaseTest {
    bytes32 internal rid;

    function setUp() public override {
        super.setUp();
        rid = _routeId(signer, salt);
    }

    /// R3-04: ST-7 now holds for every kind: a SEND, SWEEP or RESCUE signed above 1,000 bps is refused.
    function test_R3_04_maxSlippageCheckedForEveryKind() public {
        _fund(escrow, rid, address(0), 1 ether);
        for (uint8 kind; kind <= 3; ++kind) {
            RouteEscrow.Order memory o = _order(kind, kind, address(0), alice, kind == 2 ? type(uint256).max : 1 ether);
            if (kind == 1) o = _swapOrder(1, address(0), address(nvda), 1 ether, 300);
            o.maxSlippageBps = 1_001;
            bytes memory sig = _sign(escrow, o, signerPk);
            vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadSlippage.selector, uint16(1_001)));
            escrow.execute(o, sig);
        }
        RouteEscrow.Order memory s = _order(0, 0, address(0), alice, 1 ether);
        s.maxSlippageBps = 1_000;
        escrow.execute(s, _sign(escrow, s, signerPk));
        assertEq(alice.balance, 1 ether, "1,000 bps is still accepted");
    }

    /// R3-06: no order of any kind pays the Receiver implementation; SEND to another route's Receiver still works.
    function test_R3_06_receiverImplementationRefusedForEveryKind() public {
        _fund(escrow, rid, address(0), 2 ether);
        address impl = escrow.receiverImplementation();
        for (uint8 kind; kind <= 3; ++kind) {
            RouteEscrow.Order memory o = _order(kind, kind, address(0), impl, kind == 2 ? type(uint256).max : 1 ether);
            if (kind == 1) o = _swapOrder(1, address(0), address(nvda), 1 ether, 300);
            if (kind == 3) o.token = address(nvda);
            o.recipient = impl;
            bytes memory sig = _sign(escrow, o, signerPk);
            vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadRecipient.selector, impl));
            escrow.execute(o, sig);
        }
        assertEq(nvda.balanceOf(impl), 0);
        assertEq(impl.balance, 0);
        // route to route stays open: SEND to another route's deployed Receiver
        bytes32 rid2 = _routeId(vm.addr(0xB0B), keccak256("route-2"));
        address r2 = escrow.receiverOf(rid2);
        escrow.collect(rid2, new address[](0));
        assertGt(r2.code.length, 0);
        RouteEscrow.Order memory s = _order(4, 0, address(0), r2, 1 ether);
        escrow.execute(s, _sign(escrow, s, signerPk));
        assertEq(r2.balance, 1 ether);
    }
}

/// @notice R3-05, no code change: a keeper call that reverts records no liveness (BB-6 now reads "every keeper call
///         that does not revert"). A keeper whose fills keep failing for 72 h therefore opens the auction, which is
///         the intended fallback: the public path is then the auction, never a pool swap.
contract A3_R04_InfoVault is Test {
    uint256 constant T0 = 1_800_000_000;
    IPoolManager pm;
    AdvLP lp;
    MockERC20 proj;
    BuybackVault vault;
    PoolKey key;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");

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

    function test_R3_05_revertingKeeperCalls_openTheAuctionNotThePool() public {
        for (uint256 h = 1; h <= 72; ++h) {
            vm.warp(T0 + h * 1 hours);
            vm.prank(keeper);
            try vault.buyback(type(uint256).max) {} catch {}
        }
        assertEq(vault.lastKeeperActivity(), T0, "72 hourly keeper calls reverted, none recorded");
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(BuybackVault.NotKeeper.selector);
        vault.buyback(0);
        proj.transfer(stranger, 1e24);
        vm.startPrank(stranger);
        proj.approve(address(vault), type(uint256).max);
        (uint256 lot,) = vault.take(type(uint256).max, 0);
        vm.stopPrank();
        assertEq(lot, 1 ether, "the auction is open");
    }
}
