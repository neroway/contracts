// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {BaseTest} from "../Base.t.sol";

/// @notice ADV-04 regression. A whole-balance amount is accepted only for SWEEP (and RESCUE), so a SEND pays exactly
///         what was signed and a late deposit stays for the sweep. With the planner rule (the SWEEP's notBefore is at
///         or after the expiry of every other order of the route) a sweep cannot overtake a pending SEND.
contract ADV04_WholeBalanceMisroute is BaseTest {
    address internal bob = makeAddr("bob");
    address internal ret = makeAddr("return");

    function test_ADV04_wholeBalanceSendRefused_lateDepositReachesSweep() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(bare, rid, address(0), 1 ether);
        RouteEscrow.Order memory bad = _order(0, 0, address(0), bob, type(uint256).max);
        bytes memory sigBad = _sign(bare, bad, signerPk);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.WholeBalanceNotAllowed.selector, uint8(0)));
        bare.execute(bad, sigBad);

        RouteEscrow.Order memory send = _order(1, 0, address(0), bob, 1 ether);
        RouteEscrow.Order memory sweep = _order(2, 2, address(0), ret, type(uint256).max);
        sweep.notBefore = uint64(T0 + 1 days);
        vm.deal(bare.receiverOf(rid), 5 ether); // deposit 2 lands before the SEND runs
        vm.startPrank(relayer);
        bare.collect(rid, new address[](0));
        bare.execute(send, _sign(bare, send, signerPk));
        vm.stopPrank();
        assertEq(bob.balance, 1 ether, "bob gets exactly the signed amount");

        vm.warp(T0 + 1 days);
        bytes memory s2 = _sign(bare, sweep, signerPk);
        vm.prank(relayer);
        bare.execute(sweep, s2);
        assertEq(ret.balance, 5 ether, "the late deposit returns through the sweep");
    }

    function test_ADV04_sweepCannotRunWhileThePlannedSendIsLive() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(bare, rid, address(0), 3 ether);
        RouteEscrow.Order memory send = _order(0, 0, address(0), bob, 2 ether);
        send.expiry = uint64(T0 + 1 days);
        RouteEscrow.Order memory sweep = _order(1, 2, address(0), ret, type(uint256).max);
        sweep.notBefore = send.expiry; // planner rule
        bytes memory s1 = _sign(bare, send, signerPk);
        bytes memory s2 = _sign(bare, sweep, signerPk);

        vm.warp(T0 + 1 days - 1);
        vm.prank(relayer);
        vm.expectPartialRevert(RouteEscrow.TooEarly.selector);
        bare.execute(sweep, s2);
        vm.prank(relayer);
        bare.execute(send, s1);
        assertEq(bob.balance, 2 ether, "bob paid");
        vm.warp(T0 + 1 days);
        vm.prank(relayer);
        bare.execute(sweep, s2);
        assertEq(ret.balance, 1 ether, "the rest returns");
    }
}
