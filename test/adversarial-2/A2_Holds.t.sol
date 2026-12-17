// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./A2Base.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

contract A2FeeToken is A2Token {
    constructor() A2Token("FOT", 18) {}

    function transfer(address to, uint256 a) public override returns (bool) {
        uint256 fee = a / 100;
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a - fee;
        totalSupply -= fee;
        return true;
    }
}

contract A2FalseToken is A2Token {
    constructor() A2Token("FALSE", 18) {}

    function transfer(address, uint256) public pure override returns (bool) {
        return false;
    }
}

contract A2Reenter {
    RouteEscrow e;
    RouteEscrow.Order o;
    bytes sig;
    bytes public err;

    function arm(RouteEscrow e_, RouteEscrow.Order memory o_, bytes memory s_) external {
        e = e_;
        o = o_;
        sig = s_;
    }

    receive() external payable {
        if (err.length != 0) return;
        try e.execute(o, sig) {} catch (bytes memory r) {
            err = r;
        }
    }
}

/// Checks that held. Named H-*, referenced from the review's "held" list.
contract A2_Holds is A2Base {
    function _orderJson(RouteEscrow.Order memory o) internal view returns (string memory) {
        string memory types = string.concat(
            '"types":{"EIP712Domain":[{"name":"name","type":"string"},{"name":"version","type":"string"},',
            '{"name":"chainId","type":"uint256"},{"name":"verifyingContract","type":"address"}],',
            '"Order":[{"name":"salt","type":"bytes32"},{"name":"index","type":"uint8"},{"name":"kind","type":"uint8"},',
            '{"name":"token","type":"address"},{"name":"recipient","type":"address"},{"name":"amount","type":"uint256"},',
            '{"name":"tokenOut","type":"address"},{"name":"maxSlippageBps","type":"uint16"},{"name":"minOut","type":"uint256"},',
            '{"name":"notBefore","type":"uint64"},{"name":"expiry","type":"uint64"},{"name":"relayerFee","type":"uint256"}]}'
        );
        string memory domain = string.concat(
            '"domain":{"name":"Neroway","version":"1","chainId":', vm.toString(block.chainid),
            ',"verifyingContract":"', vm.toString(address(escrow)), '"}'
        );
        string memory m1 = string.concat(
            '"message":{"salt":"', vm.toString(o.salt), '","index":', vm.toString(uint256(o.index)),
            ',"kind":', vm.toString(uint256(o.kind)), ',"token":"', vm.toString(o.token),
            '","recipient":"', vm.toString(o.recipient), '","amount":"', vm.toString(o.amount), '"'
        );
        string memory m2 = string.concat(
            ',"tokenOut":"', vm.toString(o.tokenOut), '","maxSlippageBps":', vm.toString(uint256(o.maxSlippageBps)),
            ',"minOut":"', vm.toString(o.minOut), '","notBefore":', vm.toString(uint256(o.notBefore)),
            ',"expiry":', vm.toString(uint256(o.expiry)), ',"relayerFee":"', vm.toString(o.relayerFee), '"}'
        );
        return string.concat("{", types, ',"primaryType":"Order",', domain, ",", m1, m2, "}");
    }

    function test_H1_eip712OrderAndInvalidateDigestsMatchReference() public view {
        RouteEscrow.Order memory o = _order(255, 1, address(usdg), type(uint256).max);
        o.tokenOut = address(nvda);
        o.maxSlippageBps = 250;
        o.minOut = 123;
        o.notBefore = 5;
        o.relayerFee = 7;
        assertEq(escrow.orderDigest(o), vm.eip712HashTypedData(_orderJson(o)), "Order digest");

        uint8[] memory idx = new uint8[](3);
        (idx[0], idx[1], idx[2]) = (0, 7, 255);
        string memory j = string.concat(
            '{"types":{"EIP712Domain":[{"name":"name","type":"string"},{"name":"version","type":"string"},',
            '{"name":"chainId","type":"uint256"},{"name":"verifyingContract","type":"address"}],',
            '"Invalidate":[{"name":"salt","type":"bytes32"},{"name":"indices","type":"uint8[]"}]},',
            '"primaryType":"Invalidate","domain":{"name":"Neroway","version":"1","chainId":', vm.toString(block.chainid),
            ',"verifyingContract":"', vm.toString(address(escrow)), '"},"message":{"salt":"', vm.toString(salt),
            '","indices":[0,7,255]}}'
        );
        assertEq(escrow.invalidateDigest(salt, idx), vm.eip712HashTypedData(j), "Invalidate digest");
    }

    function test_H2_highSAndWrongChainRevert() public {
        _fundRouteEth(1 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), 0.1 ether);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, escrow.orderDigest(o));
        bytes32 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes memory bad = abi.encodePacked(r, bytes32(uint256(n) - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureS.selector, bytes32(uint256(n) - uint256(s))));
        escrow.execute(o, bad);
        bytes memory good = abi.encodePacked(r, s, v);
        uint256 snap = vm.snapshotState();
        vm.chainId(42161);
        vm.expectRevert(); // another signer recovered, its route is empty
        escrow.execute(o, good);
        vm.revertToState(snap);
        escrow.execute(o, good);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, routeId, 0));
        escrow.execute(o, good);
    }

    function test_H3_bitmapEdgesAndInvalidate() public {
        _fundRouteEth(1 ether);
        RouteEscrow.Order memory o255 = _order(255, 0, address(0), 0.1 ether);
        escrow.execute(o255, _signOrder(o255));
        assertTrue(escrow.isUsed(routeId, 255));
        assertFalse(escrow.isUsed(routeId, 254));
        uint8[] memory idx = new uint8[](2);
        (idx[0], idx[1]) = (0, 0);
        escrow.invalidate(salt, idx, _sign(signerPk, escrow.invalidateDigest(salt, idx)));
        RouteEscrow.Order memory o0 = _order(0, 0, address(0), 0.1 ether);
        bytes memory sig0 = _signOrder(o0);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, routeId, 0));
        escrow.execute(o0, sig0);
        assertEq(escrow.usedBitmap(routeId), (uint256(1) << 255) | 1);
    }

    function test_H4_maxAmountAndFeeBounds() public {
        _fundRouteEth(1 ether);
        RouteEscrow.Order memory o = _order(0, 2, address(0), type(uint256).max);
        o.relayerFee = 0.01 ether;
        bytes memory sig = _signOrder(o);
        vm.prank(relayer);
        escrow.execute(o, sig);
        assertEq(user.balance, 0.99 ether);
        assertEq(relayer.balance, 0.01 ether);
        assertEq(escrow.balanceOf(routeId, address(0)), 0);
        assertEq(address(escrow).balance, 0);
        RouteEscrow.Order memory o2 = _order(1, 2, address(0), type(uint256).max); // whole balance: SWEEP only since the fixes
        o2.relayerFee = 1;
        bytes memory sig2 = _signOrder(o2);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.InsufficientBalance.selector, 0, type(uint256).max, 1));
        escrow.execute(o2, sig2);
    }

    function test_H5_reentrantRecipientCannotRunASecondOrder() public {
        _fundRouteEth(1 ether);
        A2Reenter r = new A2Reenter();
        RouteEscrow.Order memory a = _order(0, 0, address(0), 0.4 ether);
        a.recipient = address(r);
        RouteEscrow.Order memory b = _order(1, 0, address(0), 0.4 ether);
        b.recipient = address(r);
        bytes memory sigB = _signOrder(b);
        r.arm(escrow, b, sigB);
        escrow.execute(a, _signOrder(a));
        assertEq(r.err(), abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        assertFalse(escrow.isUsed(routeId, 1));
        escrow.execute(b, sigB);
        assertEq(address(r).balance, 0.8 ether);
        assertEq(escrow.balanceOf(routeId, address(0)), 0.2 ether);
        assertEq(address(escrow).balance, 0.2 ether);
    }

    function test_H6_feeOnTransferCreditedByDeltaFalseTokenReverts() public {
        A2FeeToken f = new A2FeeToken();
        address rcv = escrow.receiverOf(routeId);
        f.mint(rcv, 100e18);
        address[] memory list = new address[](2);
        (list[0], list[1]) = (address(f), address(f));
        escrow.collect(routeId, list);
        assertEq(escrow.balanceOf(routeId, address(f)), 99e18);
        assertEq(f.balanceOf(address(escrow)), 99e18);

        A2FalseToken ft = new A2FalseToken();
        ft.mint(rcv, 1e18);
        list = new address[](1);
        list[0] = address(ft);
        vm.expectRevert();
        escrow.collect(routeId, list);
    }

    function test_H7_ethGateAndReceiverAddress() public {
        address rcv = escrow.receiverOf(routeId);
        assertEq(rcv.code.length, 0);
        vm.deal(rcv, 1 ether); // pre-funded before deployment
        escrow.collect(routeId, new address[](0));
        assertEq(escrow.receiverOf(routeId), rcv);
        assertGt(rcv.code.length, 0);
        escrow.collect(routeId, new address[](0)); // repeat credits nothing more
        assertEq(escrow.balanceOf(routeId, address(0)), 1 ether);
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(escrow).call{value: 1}("");
        assertFalse(ok, "direct ETH refused");
    }

    function test_H8_oracleGuards() public {
        _fundRouteEth(1 ether);
        RouteEscrow.Order memory o = _order(0, 1, address(0), 1 ether);
        o.tokenOut = address(nvda);
        o.maxSlippageBps = 100;
        bytes memory sig = _signOrder(o);
        uint256 t = vm.getBlockTimestamp();
        nvdaFeed.set(0, t);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadAnswer.selector, address(nvda), int256(0)));
        escrow.execute(o, sig);
        nvdaFeed.set(-1, t);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadAnswer.selector, address(nvda), int256(-1)));
        escrow.execute(o, sig);
        nvdaFeed.set(150e8, t - 3 days - 1);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(nvda), t - 3 days - 1));
        escrow.execute(o, sig);
        nvdaFeed.set(150e8, t + 1);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(nvda), t + 1));
        escrow.execute(o, sig);
        RouteEscrow bare = new RouteEscrow(address(0), address(0), address(0), address(0));
        vm.deal(bare.receiverOf(routeId), 1 ether);
        bare.collect(routeId, new address[](0));
        bytes memory bareSig = _sign(signerPk, bare.orderDigest(o));
        vm.expectRevert(RouteEscrow.NoVenue.selector);
        bare.execute(o, bareSig);
    }
}
