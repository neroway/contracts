// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {BaseTest} from "../Base.t.sol";
import {FeeOnTransferToken} from "../mocks/Mocks.sol";

/// @notice Balance = shares * index / 1e18; the index can fall (a negative rebase or a slashing event).
contract RebasingToken {
    string public name = "Rebasing";
    string public symbol = "REB";
    uint8 public decimals = 18;
    uint256 public index = 1e18;
    mapping(address => uint256) public shares;

    function setIndex(uint256 i) external {
        index = i;
    }

    function mint(address to, uint256 amount) external {
        shares[to] += amount * 1e18 / index;
    }

    function balanceOf(address a) public view returns (uint256) {
        return shares[a] * index / 1e18;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        uint256 s = amount * 1e18 / index;
        require(shares[msg.sender] >= s, "balance");
        shares[msg.sender] -= s;
        shares[to] += s;
        return true;
    }
}

/// @notice ADV-09. AC-1 and RL-1 assume plain tokens. A negative rebase makes the escrow hold less than the routes
///         are credited, and the shortfall lands entirely on whichever route withdraws last. A fee-on-transfer
///         token pays the relayer less than the signed fee.
contract ADV09_RebasingAndFeeTokens is BaseTest {
    address internal bob = makeAddr("bob");

    function test_ADV09_negativeRebaseShortfallFallsOnLastRoute() public {
        RebasingToken reb = new RebasingToken();
        bytes32 a = _routeId(signer, salt);
        uint256 pkB = 0xB0B;
        bytes32 saltB = keccak256("route-b");
        bytes32 b = _routeId(vm.addr(pkB), saltB);
        reb.mint(bare.receiverOf(a), 100e18);
        reb.mint(bare.receiverOf(b), 100e18);
        bare.collect(a, _tokens(address(reb)));
        bare.collect(b, _tokens(address(reb)));

        reb.setIndex(0.9e18); // -10 %
        assertLt(reb.balanceOf(address(bare)), bare.balanceOf(a, address(reb)) + bare.balanceOf(b, address(reb)));

        RouteEscrow.Order memory oa = _order(0, 2, address(reb), bob, type(uint256).max);
        bytes memory sig_oa = _sign(bare, oa, signerPk);
        vm.prank(relayer);
        bare.execute(oa, sig_oa);
        assertApproxEqAbs(reb.balanceOf(bob), 100e18, 1, "route A withdrew its full credit");

        RouteEscrow.Order memory ob = _order(0, 2, address(reb), alice, type(uint256).max);
        ob.salt = saltB;
        bytes memory sb = _sign(bare, ob, pkB);
        vm.prank(relayer);
        vm.expectRevert(bytes("balance"));
        bare.execute(ob, sb);
        emit log_named_decimal_uint("route B credited", bare.balanceOf(b, address(reb)), 18);
        emit log_named_decimal_uint("escrow actually holds", reb.balanceOf(address(bare)), 18);
    }

    function test_ADV09_feeOnTransferPaysRelayerLessThanSigned() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        bytes32 rid = _routeId(signer, salt);
        fot.mint(bare.receiverOf(rid), 1_000e18);
        bare.collect(rid, _tokens(address(fot)));
        RouteEscrow.Order memory o = _order(0, 0, address(fot), bob, 100e18);
        o.relayerFee = 10e18;
        bytes memory sig_o = _sign(bare, o, signerPk);
        vm.prank(relayer);
        bare.execute(o, sig_o);
        assertEq(IERC20(address(fot)).balanceOf(relayer), 9.9e18, "relayer got 99 % of the signed fee");
    }
}
