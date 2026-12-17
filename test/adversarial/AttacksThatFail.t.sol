// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {Receiver} from "../../src/Receiver.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {BuybackVault} from "../../src/BuybackVault.sol";
import {BaseTest} from "../Base.t.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {AdvVenueBase} from "./AdvUtils.sol";

contract ToggleRecipient {
    bool public open;

    function set(bool b) external {
        open = b;
    }

    receive() external payable {
        require(open, "closed");
    }
}

contract ReenteringRecipient {
    address public target;
    bytes public again;
    bytes public collectCall;
    bool public tried;
    bool public executeAgainOk;
    bool public collectOk;

    function arm(address t, bytes calldata a, bytes calldata c) external {
        target = t;
        again = a;
        collectCall = c;
    }

    receive() external payable {
        if (tried) return;
        tried = true;
        (executeAgainOk,) = target.call(again);
        (collectOk,) = target.call(collectCall);
    }
}

/// @notice A token whose transfer into the escrow also pushes USDG it holds into the escrow, to try to make
///         `collect` credit USDG it did not pull from the receiver.
contract SideDoorToken is MockERC20 {
    IERC20 public immutable usdgT;
    address public immutable escrowT;

    constructor(IERC20 u, address e) MockERC20("Side", "SIDE", 18) {
        usdgT = u;
        escrowT = e;
    }

    function _update(address from, address to, uint256 v) internal override {
        super._update(from, to, v);
        if (from != address(0) && to == escrowT) {
            uint256 b = usdgT.balanceOf(address(this));
            if (b != 0) usdgT.transfer(escrowT, b);
        }
    }
}

/// @notice Attacks on the escrow that FAIL. Each test passes because the attack is refused.
contract AttacksThatFail_Escrow is BaseTest {
    address internal bob = makeAddr("bob");
    address internal mallory = makeAddr("mallory");
    uint256 internal constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function _ready() internal returns (bytes32 rid, RouteEscrow.Order memory o) {
        rid = _routeId(signer, salt);
        _fund(bare, rid, address(0), 1 ether);
        o = _order(0, 0, address(0), bob, 1 ether);
    }

    function test_FAILS_highSMalleatedSignature() public {
        (, RouteEscrow.Order memory o) = _ready();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, bare.orderDigest(o));
        bytes32 s2 = bytes32(SECP_N - uint256(s));
        uint8 v2 = v == 27 ? 28 : 27;
        assertEq(ecrecover(bare.orderDigest(o), v2, r, s2), signer, "twin signature is valid for ecrecover");
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureS.selector, s2));
        bare.execute(o, abi.encodePacked(r, s2, v2));
    }

    function test_FAILS_compactSignature() public {
        (, RouteEscrow.Order memory o) = _ready();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, bare.orderDigest(o));
        bytes32 vs = bytes32(uint256(s) | (uint256(v - 27) << 255));
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, 64));
        bare.execute(o, abi.encodePacked(r, vs));
    }

    function test_FAILS_zeroAddressRecovery() public {
        (, RouteEscrow.Order memory o) = _ready();
        vm.expectRevert(ECDSA.ECDSAInvalidSignature.selector);
        bare.execute(o, abi.encodePacked(bytes32(0), bytes32(0), uint8(27)));
    }

    function test_FAILS_replayOnSecondEscrowSameChain() public {
        (bytes32 rid, RouteEscrow.Order memory o) = _ready();
        RouteEscrow other = new RouteEscrow(address(0), address(0), address(0), address(0));
        _fund(other, rid, address(0), 1 ether);
        bytes memory sig = _sign(bare, o, signerPk);
        vm.expectPartialRevert(RouteEscrow.InsufficientBalance.selector);
        other.execute(o, sig);
        assertEq(other.balanceOf(rid, address(0)), 1 ether);
    }

    function test_FAILS_replayOnOtherChain() public {
        (bytes32 rid, RouteEscrow.Order memory o) = _ready();
        bytes memory sig = _sign(bare, o, signerPk);
        vm.chainId(8453);
        vm.expectPartialRevert(RouteEscrow.InsufficientBalance.selector);
        bare.execute(o, sig);
        assertEq(bare.balanceOf(rid, address(0)), 1 ether);
    }

    function test_FAILS_signatureReusedForOtherIndexOrRecipient() public {
        (, RouteEscrow.Order memory o) = _ready();
        bytes memory sig = _sign(bare, o, signerPk);
        o.index = 1;
        vm.expectPartialRevert(RouteEscrow.InsufficientBalance.selector);
        bare.execute(o, sig);
        o.index = 0;
        o.recipient = mallory;
        vm.expectPartialRevert(RouteEscrow.InsufficientBalance.selector);
        bare.execute(o, sig);
    }

    function test_FAILS_dirtyUint8BitsInCalldata() public {
        (bytes32 rid, RouteEscrow.Order memory o) = _ready();
        bytes memory sig = _sign(bare, o, signerPk);
        bytes memory cd = abi.encodeCall(RouteEscrow.execute, (o, sig));
        cd[4 + 32 + 30] = 0x01; // index word becomes 0x0100: same low byte, dirty high bits
        (bool ok,) = address(bare).call(cd);
        assertFalse(ok, "dirty uint8 refused");
        assertFalse(bare.isUsed(rid, 0));
        (ok,) = address(bare).call(abi.encodeCall(RouteEscrow.execute, (o, sig)));
        assertTrue(ok, "clean calldata executes");
    }

    function test_FAILS_failedOrderDoesNotBurnIndex() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(bare, rid, address(0), 1 ether);
        ToggleRecipient t = new ToggleRecipient();
        RouteEscrow.Order memory o = _order(0, 0, address(0), address(t), 1 ether);
        bytes memory sig = _sign(bare, o, signerPk);
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.EthTransferFailed.selector, address(t)));
        bare.execute(o, sig);
        assertFalse(bare.isUsed(rid, 0), "index still free");
        t.set(true);
        vm.prank(relayer);
        bare.execute(o, sig);
        assertEq(address(t).balance, 1 ether);
    }

    function test_FAILS_reentrantRecipientCannotDoubleSpend() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(bare, rid, address(0), 3 ether);
        ReenteringRecipient rr = new ReenteringRecipient();
        RouteEscrow.Order memory o = _order(0, 0, address(0), address(rr), 1 ether);
        bytes memory sig = _sign(bare, o, signerPk);
        rr.arm(
            address(bare),
            abi.encodeCall(RouteEscrow.execute, (o, sig)),
            abi.encodeCall(RouteEscrow.collect, (rid, new address[](0)))
        );
        vm.prank(relayer);
        bare.execute(o, sig);
        assertTrue(rr.tried());
        assertFalse(rr.executeAgainOk(), "reentrant execute refused");
        assertFalse(rr.collectOk(), "reentrant collect refused");
        assertEq(bare.balanceOf(rid, address(0)), 2 ether, "debited once");
        assertEq(address(rr).balance, 1 ether);
    }

    function test_FAILS_donationBeforeCloneAndFrontRunCollect() public {
        bytes32 rid = _routeId(signer, salt);
        address rcv = bare.receiverOf(rid);
        assertEq(rcv.code.length, 0);
        vm.deal(rcv, 2 ether); // provider pays before any clone exists
        vm.prank(mallory);
        bare.collect(keccak256("mallory-route"), new address[](0)); // collecting another id never touches rcv
        assertEq(rcv.balance, 2 ether);
        vm.prank(mallory);
        bare.collect(rid, new address[](0)); // front-running the user's collect just does the user's work
        assertEq(bare.balanceOf(rid, address(0)), 2 ether);
        assertEq(bare.receiverOf(rid), rcv, "address unchanged after deploy (RC-1)");
    }

    function test_FAILS_receiverPushOnlyByEscrow() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(bare, rid, address(0), 1 ether);
        address rcv = bare.receiverOf(rid);
        vm.deal(rcv, 1 ether);
        vm.prank(mallory);
        vm.expectRevert(Receiver.NotEscrow.selector);
        Receiver(payable(rcv)).push(address(0));
        address impl = bare.receiverImplementation();
        vm.prank(mallory);
        vm.expectRevert(Receiver.NotEscrow.selector);
        Receiver(payable(impl)).push(address(0));
    }

    function test_FAILS_directEthToEscrowRefused() public {
        vm.deal(mallory, 1 ether);
        vm.prank(mallory);
        (bool ok,) = address(bare).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_FAILS_crossRouteSpend() public {
        bytes32 a = _routeId(signer, salt);
        uint256 pkB = 0xB0B;
        bytes32 b = _routeId(vm.addr(pkB), salt);
        _fund(bare, a, address(0), 1 ether);
        _fund(bare, b, address(0), 5 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), mallory, 2 ether);
        bytes memory sig = _sign(bare, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.InsufficientBalance.selector, 1 ether, 2 ether, 0));
        bare.execute(o, sig);
        assertEq(bare.balanceOf(b, address(0)), 5 ether);
    }

    function test_FAILS_hostileTokenCannotCreditAnotherToken() public {
        bytes32 rid = _routeId(signer, salt);
        SideDoorToken side = new SideDoorToken(IERC20(address(usdg)), address(escrow));
        usdg.mint(address(side), 1_000e6);
        side.mint(escrow.receiverOf(rid), 1e18);
        address[] memory ts = new address[](2);
        ts[0] = address(usdg);
        ts[1] = address(side);
        escrow.collect(rid, ts);
        assertEq(escrow.balanceOf(rid, address(side)), 1e18);
        assertEq(escrow.balanceOf(rid, address(usdg)), 0, "injected USDG not credited");
        assertEq(usdg.balanceOf(address(escrow)), 1_000e6, "it is a plain donation");
    }

    function test_FAILS_foreignInvalidateTouchesOnlyOwnRoute() public {
        (bytes32 rid, RouteEscrow.Order memory o) = _ready();
        uint8[] memory idx = new uint8[](1);
        idx[0] = 0;
        uint256 malloryPk = 0xBAD;
        bare.invalidate(salt, idx, _signInvalidate(bare, salt, idx, malloryPk));
        assertFalse(bare.isUsed(rid, 0));
        bytes memory sig_o = _sign(bare, o, signerPk);
        vm.prank(relayer);
        bare.execute(o, sig_o);
        assertEq(bob.balance, 1 ether);
    }

    function test_FAILS_relayerFrontRunOnlyMovesTheFee() public {
        (bytes32 rid, RouteEscrow.Order memory o) = _ready();
        _fund(bare, rid, address(0), 0.01 ether);
        o.relayerFee = 0.01 ether;
        bytes memory sig = _sign(bare, o, signerPk);
        vm.prank(mallory);
        bare.execute(o, sig);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, rid, 0));
        bare.execute(o, sig);
        assertEq(bob.balance, 1 ether, "user outcome identical");
        assertEq(mallory.balance, 0.01 ether);
    }

    function test_FAILS_stockDonatedToEscrowDoesNotBlockSwaps() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(escrow, rid, address(0), 1 ether);
        nvda.mint(address(escrow), 1e18);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig_o = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sig_o);
        assertGt(nvda.balanceOf(alice), 0);
        assertEq(usdg.allowance(address(escrow), address(venue)), 0);
    }

    function test_FAILS_eip712EncodingMatchesTheStandard() public view {
        RouteEscrow.Order memory o = _swapOrder(7, address(0), address(nvda), 1.5 ether, 250);
        o.minOut = 123;
        o.relayerFee = 0.002 ether;
        string memory domain = string.concat(
            '"domain":{"name":"Neroway","version":"1","chainId":',
            vm.toString(block.chainid),
            ',"verifyingContract":"',
            vm.toString(address(escrow)),
            '"}'
        );
        string memory dt =
            '"EIP712Domain":[{"name":"name","type":"string"},{"name":"version","type":"string"},{"name":"chainId","type":"uint256"},{"name":"verifyingContract","type":"address"}]';
        string memory ot =
            '"Order":[{"name":"salt","type":"bytes32"},{"name":"index","type":"uint8"},{"name":"kind","type":"uint8"},{"name":"token","type":"address"},{"name":"recipient","type":"address"},{"name":"amount","type":"uint256"},{"name":"tokenOut","type":"address"},{"name":"maxSlippageBps","type":"uint16"},{"name":"minOut","type":"uint256"},{"name":"notBefore","type":"uint64"},{"name":"expiry","type":"uint64"},{"name":"relayerFee","type":"uint256"}]';
        string memory m1 = string.concat(
            '"message":{"salt":"', vm.toString(o.salt), '","index":"7","kind":"1","token":"', vm.toString(o.token),
            '","recipient":"', vm.toString(o.recipient), '","amount":"', vm.toString(o.amount), '","tokenOut":"'
        );
        string memory m2 = string.concat(
            vm.toString(o.tokenOut), '","maxSlippageBps":"250","minOut":"123","notBefore":"', vm.toString(uint256(o.notBefore)),
            '","expiry":"', vm.toString(uint256(o.expiry)), '","relayerFee":"', vm.toString(o.relayerFee), '"}'
        );
        string memory json =
            string.concat('{"types":{', dt, ",", ot, '},"primaryType":"Order",', domain, ",", m1, m2, "}");
        assertEq(vm.eip712HashTypedData(json), escrow.orderDigest(o), "order digest = EIP-712");

        uint8[] memory idx = new uint8[](3);
        idx[0] = 3;
        idx[1] = 7;
        idx[2] = 200;
        string memory it = '"Invalidate":[{"name":"salt","type":"bytes32"},{"name":"indices","type":"uint8[]"}]';
        string memory im = string.concat('"message":{"salt":"', vm.toString(salt), '","indices":["3","7","200"]}');
        string memory json2 =
            string.concat('{"types":{', dt, ",", it, '},"primaryType":"Invalidate",', domain, ",", im, "}");
        assertEq(vm.eip712HashTypedData(json2), escrow.invalidateDigest(salt, idx), "invalidate digest = EIP-712");
    }
}

/// @notice Attacks on the venue and vault callbacks that FAIL.
contract AttacksThatFail_Callbacks is AdvVenueBase {
    address internal mallory = makeAddr("mallory");

    function test_FAILS_v3CallbackFromNonPool() public {
        usdg.mint(address(sv), 1_000e6); // even with a balance to steal
        vm.prank(mallory);
        vm.expectRevert(StockVenue.NotPool.selector);
        sv.uniswapV3SwapCallback(int256(1_000e6), 0, "");
    }

    function test_FAILS_v4CallbacksFromNonManager() public {
        vm.prank(mallory);
        vm.expectRevert(StockVenue.NotManager.selector);
        sv.unlockCallback("");
        BuybackVault v = new BuybackVault(address(pm), owner);
        vm.deal(address(v), 10 ether);
        vm.prank(mallory);
        vm.expectRevert(BuybackVault.NotManager.selector);
        v.unlockCallback(abi.encode(uint256(10 ether)));
    }

    function test_FAILS_stockVenueRefusesStrayEth() public {
        vm.deal(mallory, 1 ether);
        vm.prank(mallory);
        (bool ok,) = address(sv).call{value: 1 ether}("");
        assertFalse(ok);
    }
}
