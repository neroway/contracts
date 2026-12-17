// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Receiver} from "../src/Receiver.sol";
import {MockERC20} from "./mocks/Mocks.sol";

contract RejectingEscrow {
    function pushFrom(Receiver r, address token) external returns (uint256) {
        return r.push(token);
    }

    receive() external payable {
        revert("closed");
    }
}

contract AcceptingEscrow {
    function pushFrom(Receiver r, address token) external returns (uint256) {
        return r.push(token);
    }

    receive() external payable {}
}

contract ReceiverTest is Test {
    function test_push_revert_NotEscrow() public {
        AcceptingEscrow esc = new AcceptingEscrow();
        Receiver r = new Receiver(address(esc));
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(Receiver.NotEscrow.selector);
        r.push(address(0));
    }

    function test_push_sendsWholeBalanceOnlyToEscrow() public {
        AcceptingEscrow esc = new AcceptingEscrow();
        Receiver r = new Receiver(address(esc));
        MockERC20 t = new MockERC20("T", "T", 18);
        t.mint(address(r), 7 ether);
        vm.deal(address(r), 3 ether);
        assertEq(esc.pushFrom(r, address(t)), 7 ether);
        assertEq(esc.pushFrom(r, address(0)), 3 ether);
        assertEq(t.balanceOf(address(esc)), 7 ether);
        assertEq(address(esc).balance, 3 ether);
        assertEq(esc.pushFrom(r, address(0)), 0, "empty push moves nothing");
    }

    function test_push_revert_EthTransferFailed() public {
        RejectingEscrow esc = new RejectingEscrow();
        Receiver r = new Receiver(address(esc));
        vm.deal(address(r), 1 ether);
        vm.expectRevert(Receiver.EthTransferFailed.selector);
        esc.pushFrom(r, address(0));
    }

    function test_receive_acceptsEth() public {
        Receiver r = new Receiver(address(1));
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(r).call{value: 1 ether}("");
        assertTrue(ok);
    }
}
