// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {BaseTest} from "../Base.t.sol";

/// @notice ADV-05. RC-4 ("funds sent to a route's Receiver always end up credited to that route id") is false for
///         any token with a registered feed other than USDG: `collect` refuses it (ST-1) and the Receiver can send
///         only to the escrow, so the tokens stay in the Receiver forever. A SWAP_STOCK whose recipient is a
///         Receiver (for example the user's next route) passes every escrow check and locks the output.
/// @notice ADV-05 regression. A stock token in a Receiver leaves through a signed RESCUE straight to the recipient,
///         never through the escrow; and a SWAP_STOCK whose recipient is a deployed Receiver is refused.
contract ADV05_StockLockedInReceiver is BaseTest {
    function test_ADV05_stockInReceiverIsRescued() public {
        bytes32 rid = _routeId(signer, salt);
        address rcv = escrow.receiverOf(rid);
        nvda.mint(rcv, 5e18);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, address(nvda)));
        escrow.collect(rid, _tokens(address(nvda)));
        RouteEscrow.Order memory o = _order(0, 3, address(nvda), alice, type(uint256).max);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sig);
        assertEq(nvda.balanceOf(alice), 5e18, "rescued to the signed recipient");
        assertEq(nvda.balanceOf(rcv), 0);
        assertEq(nvda.balanceOf(address(escrow)), 0, "ST-1 holds");
    }

    function test_ADV05_swapToADeployedReceiverRefused() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(escrow, rid, address(0), 1 ether);
        bytes32 next = _routeId(signer, keccak256("route-2"));
        _fund(escrow, next, address(0), 1); // the next route's receiver is deployed
        address nextRcv = escrow.receiverOf(next);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        o.recipient = nextRcv;
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadRecipient.selector, nextRcv));
        escrow.execute(o, sig);
        assertEq(nvda.balanceOf(nextRcv), 0);
    }

    function test_ADV05_swapToAnUndeployedReceiverIsRecoverable() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(escrow, rid, address(0), 1 ether);
        uint256 nextPk = 0xB0B;
        bytes32 nextSalt = keccak256("route-2");
        bytes32 next = _routeId(vm.addr(nextPk), nextSalt);
        address nextRcv = escrow.receiverOf(next);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        o.recipient = nextRcv; // not deployed yet: cannot be told apart from any address
        escrow.execute(o, _sign(escrow, o, signerPk));
        uint256 out = nvda.balanceOf(nextRcv);
        assertGt(out, 0);
        RouteEscrow.Order memory r = _order(0, 3, address(nvda), alice, type(uint256).max);
        r.salt = nextSalt;
        escrow.execute(r, _sign(escrow, r, nextPk));
        assertEq(nvda.balanceOf(alice), out, "the next route's signer rescues it");
    }
}
