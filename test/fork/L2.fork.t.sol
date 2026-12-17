// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";

interface IWETH9 {
    function deposit() external payable;
}

/// @notice The escrow as deployed on Arbitrum One and Base: no venue, no registry. SEND, SWEEP and collect with the
///         chain's real ETH, WETH and native USDC, at the latest block. SWAP_STOCK must revert NoVenue.
abstract contract L2ForkBase is Test {
    RouteEscrow escrow;
    uint256 pk = 0xB0B;
    bytes32 salt = keccak256("l2-route");
    bytes32 rid;
    address rc;
    address alice = makeAddr("neroway-fork-recipient");
    address relayer = makeAddr("relayer");

    function _rpcVar() internal pure virtual returns (string memory);
    function _chainId() internal pure virtual returns (uint256);
    function _weth() internal pure virtual returns (address);
    function _usdc() internal pure virtual returns (address);

    function setUp() public {
        string memory rpc = vm.envOr(_rpcVar(), string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, _chainId());
        escrow = new RouteEscrow(address(0), address(0), address(0), address(0));
        rid = keccak256(abi.encode(vm.addr(pk), salt));
        rc = escrow.receiverOf(rid);
        assertEq(alice.code.length, 0, "recipient has no code");
        // fund the receiver as a user would: plain transfers to its address before it exists
        vm.deal(rc, 1 ether);
        vm.deal(address(this), 2 ether);
        IWETH9(_weth()).deposit{value: 0.5 ether}();
        IERC20(_weth()).transfer(rc, 0.5 ether);
        deal(_usdc(), rc, 2_500e6);
    }

    function _tokens() internal view returns (address[] memory ts) {
        ts = new address[](2);
        ts[0] = _weth();
        ts[1] = _usdc();
    }

    function _order(uint8 index, uint8 kind, address token, address to, uint256 amount, uint256 fee)
        internal
        view
        returns (RouteEscrow.Order memory)
    {
        return RouteEscrow.Order({
            salt: salt,
            index: index,
            kind: kind,
            token: token,
            recipient: to,
            amount: amount,
            tokenOut: address(0),
            maxSlippageBps: 0,
            minOut: 0,
            notBefore: 0,
            expiry: uint64(block.timestamp + 1 days),
            relayerFee: fee
        });
    }

    function _sign(RouteEscrow.Order memory o) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, escrow.orderDigest(o));
        return abi.encodePacked(r, s, v);
    }

    function test_fork_collectRealAssets() public {
        assertEq(rc.code.length, 0, "receiver not deployed before collect");
        escrow.collect(rid, _tokens());
        assertGt(rc.code.length, 0);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
        assertEq(escrow.balanceOf(rid, _weth()), 0.5 ether);
        assertEq(escrow.balanceOf(rid, _usdc()), 2_500e6);
        assertEq(rc.balance, 0);
        assertEq(IERC20(_usdc()).balanceOf(rc), 0);
        // a second deposit to the same address is collected again
        deal(_usdc(), rc, 100e6);
        escrow.collect(rid, _tokens());
        assertEq(escrow.balanceOf(rid, _usdc()), 2_600e6);
        console2.log("chain, block", block.chainid, block.number);
    }

    function test_fork_sendAndSweep() public {
        escrow.collect(rid, _tokens());
        // SEND USDC with a relayer fee
        RouteEscrow.Order memory o = _order(0, 0, _usdc(), alice, 1_000e6, 2e6);
        bytes memory sig = _sign(o);
        vm.prank(relayer);
        escrow.execute(o, sig);
        assertEq(IERC20(_usdc()).balanceOf(alice), 1_000e6);
        assertEq(IERC20(_usdc()).balanceOf(relayer), 2e6);
        assertEq(escrow.balanceOf(rid, _usdc()), 1_498e6);
        // SEND ETH and WETH
        o = _order(1, 0, address(0), alice, 0.4 ether, 0);
        escrow.execute(o, _sign(o));
        assertEq(alice.balance, 0.4 ether);
        o = _order(2, 0, _weth(), alice, 0.5 ether, 0);
        escrow.execute(o, _sign(o));
        assertEq(IERC20(_weth()).balanceOf(alice), 0.5 ether);
        // the same index cannot run twice
        sig = _sign(o);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, rid, uint8(2)));
        escrow.execute(o, sig);
        // SWEEP the rest of the USDC and ETH, fee to the relayer
        o = _order(255, 2, _usdc(), alice, type(uint256).max, 1e6);
        sig = _sign(o);
        vm.prank(relayer);
        escrow.execute(o, sig);
        assertEq(IERC20(_usdc()).balanceOf(alice), 2_497e6);
        assertEq(IERC20(_usdc()).balanceOf(relayer), 3e6);
        assertEq(escrow.balanceOf(rid, _usdc()), 0);
        o = _order(254, 2, address(0), alice, type(uint256).max, 0);
        escrow.execute(o, _sign(o));
        assertEq(alice.balance, 1 ether);
        assertEq(address(escrow).balance, 0);
        assertEq(IERC20(_usdc()).balanceOf(address(escrow)), 0);
    }

    function test_fork_swapRevertsNoVenue() public {
        escrow.collect(rid, _tokens());
        RouteEscrow.Order memory o = _order(0, 1, address(0), alice, 0.1 ether, 0);
        o.tokenOut = _usdc();
        o.maxSlippageBps = 100;
        bytes memory sig = _sign(o);
        vm.expectRevert(RouteEscrow.NoVenue.selector);
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
    }

    function test_fork_domainBindsChain() public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Neroway"),
                keccak256("1"),
                _chainId(),
                address(escrow)
            )
        );
        assertEq(escrow.DOMAIN_SEPARATOR(), expected);
    }
}

contract ArbitrumForkTest is L2ForkBase {
    function _rpcVar() internal pure override returns (string memory) {
        return "FORK_RPC_42161";
    }

    function _chainId() internal pure override returns (uint256) {
        return 42161;
    }

    function _weth() internal pure override returns (address) {
        return 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    }

    function _usdc() internal pure override returns (address) {
        return 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    }
}

contract BaseForkTest is L2ForkBase {
    function _rpcVar() internal pure override returns (string memory) {
        return "FORK_RPC_8453";
    }

    function _chainId() internal pure override returns (uint256) {
        return 8453;
    }

    function _weth() internal pure override returns (address) {
        return 0x4200000000000000000000000000000000000006;
    }

    function _usdc() internal pure override returns (address) {
        return 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    }
}
