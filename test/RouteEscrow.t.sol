// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseTest} from "./Base.t.sol";
import {RouteEscrow} from "../src/RouteEscrow.sol";
import {Receiver} from "../src/Receiver.sol";
import {FeedRegistry} from "../src/FeedRegistry.sol";
import {
    MockERC20,
    BlockableToken,
    FeeOnTransferToken,
    FalseReturnToken,
    ReentrantToken,
    MockAggregator,
    MockStockVenue,
    EthRejecter
} from "./mocks/Mocks.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

contract ReenterOnReceive {
    RouteEscrow public e;
    RouteEscrow.Order public o;
    bytes public sig;
    bool public tried;
    bool public succeeded;

    function set(RouteEscrow e_, RouteEscrow.Order memory o_, bytes memory sig_) external {
        e = e_;
        o = o_;
        sig = sig_;
    }

    receive() external payable {
        if (tried) return;
        tried = true;
        try e.execute(o, sig) {
            succeeded = true;
        } catch {}
    }
}

contract RouteEscrowTest is BaseTest {
    bytes32 internal rid;

    function setUp() public override {
        super.setUp();
        rid = _routeId(signer, salt);
    }

    // ================================================================== constructor and receive

    function test_constructor_partialConfigReverts() public {
        vm.expectRevert(RouteEscrow.BadConfig.selector);
        new RouteEscrow(address(venue), address(0), address(0), address(0));
        vm.expectRevert(RouteEscrow.BadConfig.selector);
        new RouteEscrow(address(0), address(registry), address(0), address(0));
        vm.expectRevert(RouteEscrow.BadConfig.selector);
        new RouteEscrow(address(0), address(0), address(usdg), address(0));
        vm.expectRevert(RouteEscrow.BadConfig.selector);
        new RouteEscrow(address(venue), address(registry), address(0), address(0));
    }

    function test_constructor_fullAndEmptyConfig() public view {
        assertEq(escrow.stockVenue(), address(venue));
        assertEq(escrow.feedRegistry(), address(registry));
        assertEq(escrow.usdg(), address(usdg));
        assertEq(bare.stockVenue(), address(0));
        assertEq(Receiver(payable(escrow.receiverImplementation())).escrow(), address(escrow));
    }

    function test_receive_rejectsDirectEth() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(escrow).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(bytes4(ret), RouteEscrow.EthNotAccepted.selector);
    }

    function test_domainSeparator_bindsChainAndEscrow() public {
        bytes32 a = escrow.DOMAIN_SEPARATOR();
        assertTrue(a != bare.DOMAIN_SEPARATOR(), "escrow address in domain");
        vm.chainId(42161);
        assertTrue(a != escrow.DOMAIN_SEPARATOR(), "chain id in domain");
    }

    // ================================================================== collect

    function test_receiverOf_sameBeforeAndAfterDeploy() public {
        address before = escrow.receiverOf(rid);
        assertEq(before.code.length, 0);
        escrow.collect(rid, new address[](0));
        assertEq(escrow.receiverOf(rid), before);
        assertGt(before.code.length, 0);
    }

    function test_collect_creditsEth() public {
        vm.deal(escrow.receiverOf(rid), 2 ether);
        vm.expectEmit(address(escrow));
        emit RouteEscrow.Collected(rid, address(0), 2 ether);
        escrow.collect(rid, new address[](0));
        assertEq(escrow.balanceOf(rid, address(0)), 2 ether);
        assertEq(address(escrow).balance, 2 ether);
        assertEq(escrow.receiverOf(rid).balance, 0);
    }

    function test_collect_creditsToken() public {
        usdg.mint(escrow.receiverOf(rid), 500e6);
        escrow.collect(rid, _tokens(address(usdg)));
        assertEq(escrow.balanceOf(rid, address(usdg)), 500e6);
        assertEq(usdg.balanceOf(address(escrow)), 500e6);
    }

    function test_collect_isPermissionless() public {
        vm.deal(escrow.receiverOf(rid), 1 ether);
        vm.prank(makeAddr("stranger"));
        escrow.collect(rid, new address[](0));
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
    }

    function test_collect_repeatedNeverDoubleCredits() public {
        vm.deal(escrow.receiverOf(rid), 1 ether);
        usdg.mint(escrow.receiverOf(rid), 10e6);
        address[] memory ts = _tokens(address(usdg));
        escrow.collect(rid, ts);
        escrow.collect(rid, ts);
        escrow.collect(rid, ts);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
        assertEq(escrow.balanceOf(rid, address(usdg)), 10e6);
        vm.deal(escrow.receiverOf(rid), 0.5 ether);
        escrow.collect(rid, ts);
        assertEq(escrow.balanceOf(rid, address(0)), 1.5 ether);
    }

    function test_collect_duplicateTokenCreditedOnce() public {
        usdg.mint(escrow.receiverOf(rid), 10e6);
        address[] memory ts = new address[](3);
        ts[0] = address(usdg);
        ts[1] = address(usdg);
        ts[2] = address(0);
        vm.deal(escrow.receiverOf(rid), 1 ether);
        escrow.collect(rid, ts);
        assertEq(escrow.balanceOf(rid, address(usdg)), 10e6);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
    }

    function test_collect_feeOnTransferCreditsDelta() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.mint(escrow.receiverOf(rid), 1000 ether);
        escrow.collect(rid, _tokens(address(fot)));
        assertEq(escrow.balanceOf(rid, address(fot)), 990 ether, "credited what arrived");
        assertEq(fot.balanceOf(address(escrow)), 990 ether);
    }

    function test_collect_falseReturnTokenReverts() public {
        FalseReturnToken f = new FalseReturnToken();
        f.mint(escrow.receiverOf(rid), 5 ether);
        f.setFailing(true);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(f)));
        escrow.collect(rid, _tokens(address(f)));
        assertEq(escrow.balanceOf(rid, address(f)), 0);
        f.setFailing(false);
        escrow.collect(rid, _tokens(address(f)));
        assertEq(escrow.balanceOf(rid, address(f)), 5 ether);
    }

    function test_collect_refusesStockToken() public {
        nvda.mint(escrow.receiverOf(rid), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StockTokenRefused.selector, address(nvda)));
        escrow.collect(rid, _tokens(address(nvda)));
        assertEq(nvda.balanceOf(address(escrow)), 0);
    }

    function test_collect_bareEscrowTakesAnyToken() public {
        nvda.mint(bare.receiverOf(rid), 1 ether);
        bare.collect(rid, _tokens(address(nvda)));
        assertEq(bare.balanceOf(rid, address(nvda)), 1 ether);
    }

    function test_collect_creditsOnlyThatRoute() public {
        bytes32 other = _routeId(signer, keccak256("route-2"));
        vm.deal(escrow.receiverOf(rid), 1 ether);
        vm.deal(escrow.receiverOf(other), 3 ether);
        escrow.collect(rid, new address[](0));
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
        assertEq(escrow.balanceOf(other, address(0)), 0);
        escrow.collect(other, new address[](0));
        assertEq(escrow.balanceOf(other, address(0)), 3 ether);
    }

    function test_collect_nothingToCollectEmitsNothing() public {
        vm.recordLogs();
        escrow.collect(rid, _tokens(address(usdg)));
        assertEq(vm.getRecordedLogs().length, 0);
    }

    // ================================================================== execute: SEND and SWEEP

    function test_execute_sendEth() public {
        _fund(escrow, rid, address(0), 2 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, 0.5 ether);
        o.relayerFee = 0.001 ether;
        uint256 rBefore = relayer.balance;
        bytes memory sg = _sign(escrow, o, signerPk);
        vm.expectEmit(address(escrow));
        emit RouteEscrow.Executed(rid, 0, 0);
        vm.prank(relayer);
        escrow.execute(o, sg);
        assertEq(alice.balance, 0.5 ether);
        assertEq(relayer.balance - rBefore, 0.001 ether, "RL-1 exact fee");
        assertEq(escrow.balanceOf(rid, address(0)), 2 ether - 0.501 ether, "AC-3");
        assertTrue(escrow.isUsed(rid, 0));
    }

    function test_execute_sendToken() public {
        _fund(escrow, rid, address(usdg), 1000e6);
        RouteEscrow.Order memory o = _order(3, 0, address(usdg), alice, 400e6);
        o.relayerFee = 1e6;
        bytes memory sg = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sg);
        assertEq(usdg.balanceOf(alice), 400e6);
        assertEq(usdg.balanceOf(relayer), 1e6);
        assertEq(escrow.balanceOf(rid, address(usdg)), 599e6);
    }

    function test_execute_sweepWholeBalance() public {
        _fund(escrow, rid, address(usdg), 1000e6);
        RouteEscrow.Order memory o = _order(255, 2, address(usdg), alice, type(uint256).max);
        o.relayerFee = 2e6;
        bytes memory sg = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sg);
        assertEq(usdg.balanceOf(alice), 998e6);
        assertEq(usdg.balanceOf(relayer), 2e6);
        assertEq(escrow.balanceOf(rid, address(usdg)), 0);
        assertTrue(escrow.isUsed(rid, 255));
    }

    function test_execute_anyoneMaySubmit() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _order(1, 0, address(0), alice, 1 ether);
        vm.prank(makeAddr("someone"));
        escrow.execute(o, _sign(escrow, o, signerPk));
        assertEq(alice.balance, 1 ether);
    }

    function test_execute_timeBoundsInclusive() public {
        _fund(escrow, rid, address(0), 3 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, 1 ether);
        o.notBefore = uint64(T0 + 100);
        o.expiry = uint64(T0 + 200);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.warp(T0 + 99);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.TooEarly.selector, uint64(T0 + 100)));
        escrow.execute(o, sig);
        vm.warp(T0 + 100);
        escrow.execute(o, sig);

        RouteEscrow.Order memory p = _order(1, 0, address(0), alice, 1 ether);
        p.expiry = uint64(T0 + 200);
        bytes memory sigP = _sign(escrow, p, signerPk);
        vm.warp(T0 + 200);
        escrow.execute(p, sigP); // at expiry: allowed

        RouteEscrow.Order memory q = _order(2, 0, address(0), alice, 1 ether);
        q.expiry = uint64(T0 + 200);
        bytes memory sigQ = _sign(escrow, q, signerPk);
        vm.warp(T0 + 201);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.Expired.selector, uint64(T0 + 200)));
        escrow.execute(q, sigQ);
    }

    function test_execute_revert_BadKind() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _order(0, 4, address(0), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadKind.selector, uint8(4)));
        escrow.execute(o, sig);
    }

    function test_execute_revert_BadRecipient() public {
        _fund(escrow, rid, address(usdg), 10e6);
        RouteEscrow.Order memory o = _order(0, 0, address(usdg), address(0), 1e6);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadRecipient.selector, address(0)));
        escrow.execute(o, sig);
        o.recipient = address(escrow);
        sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadRecipient.selector, address(escrow)));
        escrow.execute(o, sig);
    }

    function test_execute_revert_IndexUsed_noReplay() public {
        _fund(escrow, rid, address(0), 3 ether);
        RouteEscrow.Order memory o = _order(7, 0, address(0), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        escrow.execute(o, sig);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, rid, uint8(7)));
        escrow.execute(o, sig);
        assertEq(alice.balance, 1 ether);
        // a different order with the same index is refused too
        RouteEscrow.Order memory p = _order(7, 0, address(0), alice, 0.5 ether);
        bytes memory sigP = _sign(escrow, p, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, rid, uint8(7)));
        escrow.execute(p, sigP);
    }

    function test_execute_revert_ZeroAmount() public {
        _fund(escrow, rid, address(usdg), 5e6);
        RouteEscrow.Order memory o = _order(0, 0, address(usdg), alice, 0);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(RouteEscrow.ZeroAmount.selector);
        escrow.execute(o, sig);
        // a whole-balance order on a balance equal to the fee resolves to zero
        RouteEscrow.Order memory p = _order(1, 2, address(usdg), alice, type(uint256).max);
        p.relayerFee = 5e6;
        bytes memory sigP = _sign(escrow, p, signerPk);
        vm.expectRevert(RouteEscrow.ZeroAmount.selector);
        escrow.execute(p, sigP);
        assertFalse(escrow.isUsed(rid, 1), "sweep stays usable");
    }

    function test_execute_revert_InsufficientBalance() public {
        _fund(escrow, rid, address(usdg), 5e6);
        RouteEscrow.Order memory o = _order(0, 0, address(usdg), alice, 5e6);
        o.relayerFee = 1;
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.InsufficientBalance.selector, 5e6, 5e6, 1));
        escrow.execute(o, sig);
        RouteEscrow.Order memory p = _order(1, 2, address(usdg), alice, type(uint256).max);
        p.relayerFee = 6e6;
        bytes memory sigP = _sign(escrow, p, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.InsufficientBalance.selector, 5e6, type(uint256).max, 6e6));
        escrow.execute(p, sigP);
    }

    function test_execute_revert_EthTransferFailed_recipient() public {
        _fund(escrow, rid, address(0), 1 ether);
        EthRejecter rej = new EthRejecter();
        RouteEscrow.Order memory o = _order(0, 0, address(0), address(rej), 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.EthTransferFailed.selector, address(rej)));
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether, "RL-2 nothing debited");
        assertFalse(escrow.isUsed(rid, 0), "RL-2 index not consumed");
    }

    function test_execute_revert_EthTransferFailed_relayer() public {
        _fund(escrow, rid, address(0), 1 ether);
        EthRejecter rej = new EthRejecter();
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, 0.5 ether);
        o.relayerFee = 0.01 ether;
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.prank(address(rej));
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.EthTransferFailed.selector, address(rej)));
        escrow.execute(o, sig);
        assertEq(alice.balance, 0, "RL-2 payout rolled back");
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
    }

    function test_execute_revert_badSignature() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, uint256(3)));
        escrow.execute(o, hex"010203");
        bytes memory junk = new bytes(65);
        vm.expectRevert(ECDSA.ECDSAInvalidSignature.selector);
        escrow.execute(o, junk);
    }

    function test_execute_otherSignerCannotMoveRoute() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, 0xBEEF); // another key, same salt
        bytes32 otherRoute = _routeId(vm.addr(0xBEEF), salt);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.InsufficientBalance.selector, 0, 1 ether, 0));
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether, "AU-1");
        assertEq(escrow.balanceOf(otherRoute, address(0)), 0);
    }

    /// @dev AU-2: every field is bound by the signature.
    function testFuzz_execute_tamperedFieldReverts(uint8 field) public {
        field = uint8(bound(field, 0, 11));
        _fund(escrow, rid, address(0), 10 ether);
        _fund(escrow, rid, address(usdg), 10_000e6);
        RouteEscrow.Order memory o = _order(5, 0, address(0), alice, 1 ether);
        o.relayerFee = 0.01 ether;
        o.notBefore = uint64(T0 - 1);
        bytes memory sig = _sign(escrow, o, signerPk);
        RouteEscrow.Order memory t = _copy(o);
        if (field == 0) t.salt = keccak256("other");
        else if (field == 1) t.index = 6;
        else if (field == 2) t.kind = 2;
        else if (field == 3) t.token = address(usdg);
        else if (field == 4) t.recipient = relayer;
        else if (field == 5) t.amount = 2 ether;
        else if (field == 6) t.tokenOut = address(nvda);
        else if (field == 7) t.maxSlippageBps = 1;
        else if (field == 8) t.minOut = 1;
        else if (field == 9) t.notBefore = uint64(T0 - 2);
        else if (field == 10) t.expiry = uint64(T0 + 31 days);
        else t.relayerFee = 0.02 ether;
        uint256 aliceBefore = alice.balance;
        vm.prank(relayer);
        (bool ok,) = address(escrow).call(abi.encodeCall(RouteEscrow.execute, (t, sig)));
        assertFalse(ok, "tampered order executed");
        assertEq(escrow.balanceOf(rid, address(0)), 10 ether);
        assertEq(alice.balance, aliceBefore);
        // the untouched order still works
        vm.prank(relayer);
        escrow.execute(o, sig);
        assertEq(alice.balance, aliceBefore + 1 ether);
    }

    function test_execute_crossChainReplayReverts() public {
        _fund(escrow, rid, address(0), 2 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.chainId(8453);
        (bool ok,) = address(escrow).call(abi.encodeCall(RouteEscrow.execute, (o, sig)));
        assertFalse(ok, "AU-3 other chain");
        assertEq(escrow.balanceOf(rid, address(0)), 2 ether);
        vm.chainId(31337);
        escrow.execute(o, sig);
        assertEq(alice.balance, 1 ether);
    }

    function test_execute_crossEscrowReplayReverts() public {
        _fund(escrow, rid, address(0), 1 ether);
        _fund(bare, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(0), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        (bool ok,) = address(bare).call(abi.encodeCall(RouteEscrow.execute, (o, sig)));
        assertFalse(ok, "AU-3 other escrow");
        assertEq(bare.balanceOf(rid, address(0)), 1 ether);
    }

    function test_execute_falseReturnTokenReverts() public {
        FalseReturnToken f = new FalseReturnToken();
        f.mint(escrow.receiverOf(rid), 5 ether);
        escrow.collect(rid, _tokens(address(f)));
        f.setFailing(true);
        RouteEscrow.Order memory o = _order(0, 0, address(f), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(f)));
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(f)), 5 ether);
        assertFalse(escrow.isUsed(rid, 0));
    }

    function testFuzz_execute_debitsExactly(uint256 funded, uint256 amount, uint256 fee) public {
        funded = bound(funded, 1, 1e30);
        fee = bound(fee, 0, funded - 1);
        amount = bound(amount, 1, funded - fee);
        _fund(escrow, rid, address(usdg), funded);
        RouteEscrow.Order memory o = _order(9, 0, address(usdg), alice, amount);
        o.relayerFee = fee;
        bytes memory sg = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sg);
        assertEq(escrow.balanceOf(rid, address(usdg)), funded - amount - fee);
        assertEq(usdg.balanceOf(alice), amount);
        assertEq(usdg.balanceOf(relayer), fee);
        assertEq(usdg.balanceOf(address(escrow)), funded - amount - fee, "AC-1 equality");
    }

    function _copy(RouteEscrow.Order memory o) internal pure returns (RouteEscrow.Order memory c) {
        c = abi.decode(abi.encode(o), (RouteEscrow.Order));
    }

    // ================================================================== invalidate

    function test_invalidate_thenExecuteReverts() public {
        _fund(escrow, rid, address(0), 1 ether);
        uint8[] memory idx = new uint8[](2);
        idx[0] = 4;
        idx[1] = 200;
        bytes memory isig = _signInvalidate(escrow, salt, idx, signerPk);
        vm.expectEmit(address(escrow));
        emit RouteEscrow.Invalidated(rid, (uint256(1) << 4) | (uint256(1) << 200));
        vm.prank(relayer);
        escrow.invalidate(salt, idx, isig);
        assertTrue(escrow.isUsed(rid, 4));
        assertTrue(escrow.isUsed(rid, 200));
        assertFalse(escrow.isUsed(rid, 5));
        RouteEscrow.Order memory o = _order(4, 0, address(0), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.IndexUsed.selector, rid, uint8(4)));
        escrow.execute(o, sig);
        // replaying the invalidation is harmless
        escrow.invalidate(salt, idx, isig);
        assertEq(escrow.usedBitmap(rid), (uint256(1) << 4) | (uint256(1) << 200));
    }

    function test_invalidate_revert_NoIndices() public {
        uint8[] memory idx = new uint8[](0);
        bytes memory isig = _signInvalidate(escrow, salt, idx, signerPk);
        vm.expectRevert(RouteEscrow.NoIndices.selector);
        escrow.invalidate(salt, idx, isig);
    }

    function test_invalidate_otherSignerTouchesOnlyItsRoute() public {
        uint8[] memory idx = new uint8[](1);
        idx[0] = 1;
        bytes memory isig = _signInvalidate(escrow, salt, idx, 0xBEEF);
        escrow.invalidate(salt, idx, isig);
        assertFalse(escrow.isUsed(rid, 1));
        assertTrue(escrow.isUsed(_routeId(vm.addr(0xBEEF), salt), 1));
    }

    function test_invalidate_tamperedIndicesHitOtherRoute() public {
        uint8[] memory idx = new uint8[](1);
        idx[0] = 1;
        bytes memory isig = _signInvalidate(escrow, salt, idx, signerPk);
        idx[0] = 2;
        escrow.invalidate(salt, idx, isig); // recovers some other address
        assertFalse(escrow.isUsed(rid, 1));
        assertFalse(escrow.isUsed(rid, 2));
    }

    function test_invalidate_badSignatureReverts() public {
        uint8[] memory idx = new uint8[](1);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, uint256(0)));
        escrow.invalidate(salt, idx, "");
    }

    // ================================================================== SWAP_STOCK

    function test_swap_ethToStock() public {
        _fund(escrow, rid, address(0), 2 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        o.relayerFee = 0.001 ether;
        uint256 rBefore = relayer.balance;
        bytes memory sg = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sg);
        uint256 expectOut = uint256(1 ether) * (uint256(2000e18) * 997 / 1000 / 180) / 1e18;
        assertEq(nvda.balanceOf(alice), expectOut, "ST-2 paid to recipient");
        assertEq(nvda.balanceOf(address(escrow)), 0, "ST-1");
        assertEq(escrow.balanceOf(rid, address(0)), 2 ether - 1.001 ether);
        assertEq(relayer.balance - rBefore, 0.001 ether);
        assertEq(address(venue).balance, 1 ether);
    }

    function test_swap_usdgToStock() public {
        _fund(escrow, rid, address(usdg), 1000e6);
        RouteEscrow.Order memory o = _swapOrder(0, address(usdg), address(nvda), 180e6, 50);
        o.relayerFee = 1e6;
        bytes memory sg = _sign(escrow, o, signerPk);
        vm.prank(relayer);
        escrow.execute(o, sg);
        assertEq(nvda.balanceOf(alice), uint256(180e6) * (uint256(1e12) * 1e18 * 997 / 1000 / 180) / 1e18);
        assertEq(usdg.balanceOf(relayer), 1e6);
        assertEq(usdg.balanceOf(address(escrow)), 1000e6 - 181e6);
        assertEq(usdg.allowance(address(escrow), address(venue)), 0);
    }

    function test_swap_oracleMinimumMath() public {
        // 1 ETH at $2000 into NVDA at $180, 1 % slippage
        assertEq(escrow.oracleMinimum(address(0), address(nvda), 1 ether, 100), uint256(2000e18) / 180 * 9900 / 10_000);
        // 180 USDG (6 decimals) into NVDA (18 decimals), no slippage
        assertEq(escrow.oracleMinimum(address(usdg), address(nvda), 180e6, 0), 1e18);
        // into a 6-decimal stock with a 18-decimal feed: the "down > up" branch
        MockERC20 six = new MockERC20("Six", "SIX", 6);
        MockAggregator f18 = new MockAggregator(18, 50e18);
        vm.prank(owner);
        registry.addFeed(address(six), address(f18), MAX_AGE);
        // 1 ETH = 2000 / 50 = 40 SIX = 40e6 raw
        assertEq(escrow.oracleMinimum(address(0), address(six), 1 ether, 0), 40e6);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadSlippage.selector, uint16(1_001)));
        escrow.oracleMinimum(address(0), address(nvda), 1 ether, 1_001);
    }

    function test_swap_minOutAboveOracleIsEnforced() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 500);
        o.minOut = 11.1 ether; // venue pays about 11.08
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(bytes("min"));
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
    }

    function test_swap_oracleMinimumIsEnforced() public {
        _fund(escrow, rid, address(0), 1 ether);
        // 10 bps leaves a minimum above the venue's 0.3 % worse rate
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 10);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(bytes("min"));
        escrow.execute(o, sig);
    }

    function test_swap_revert_BelowMinimum_shortVenue() public {
        _fund(escrow, rid, address(0), 1 ether);
        venue.setMode(venue.SHORT());
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        uint256 minEff = escrow.oracleMinimum(address(0), address(nvda), 1 ether, 100);
        uint256 paid = uint256(1 ether) * (uint256(2000e18) * 997 / 1000 / 180) / 1e18 / 2;
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BelowMinimum.selector, paid, minEff));
        escrow.execute(o, sig);
    }

    function test_swap_revert_EscrowHoldsStock() public {
        _fund(escrow, rid, address(0), 1 ether);
        venue.setMode(venue.TO_CALLER());
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        // recipient got nothing, so the minimum check fires first; a venue paying both is caught by the next test
        vm.expectRevert();
        escrow.execute(o, sig);
        assertEq(nvda.balanceOf(address(escrow)), 0);
    }

    function test_swap_revert_EscrowHoldsStock_evenWhenRecipientPaid() public {
        DoublePayVenue dv = new DoublePayVenue();
        RouteEscrow e = new RouteEscrow(address(dv), address(registry), address(usdg), address(0));
        _fund(e, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 1_000);
        bytes memory sig = _sign(e, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.EscrowHoldsStock.selector, address(nvda)));
        e.execute(o, sig);
    }

    function test_swap_revert_VenueInputMismatch() public {
        _fund(escrow, rid, address(usdg), 1000e6);
        venue.setMode(venue.UNDERPULL());
        RouteEscrow.Order memory o = _swapOrder(0, address(usdg), address(nvda), 180e6, 1_000);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(RouteEscrow.VenueInputMismatch.selector);
        escrow.execute(o, sig);
    }

    function test_swap_venueRevertBubbles() public {
        _fund(escrow, rid, address(0), 1 ether);
        venue.setMode(venue.REVERTS());
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(MockStockVenue.VenueReverted.selector);
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
    }

    function test_swap_revert_NoVenue() public {
        _fund(bare, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(bare, o, signerPk);
        vm.expectRevert(RouteEscrow.NoVenue.selector);
        bare.execute(o, sig);
    }

    function test_swap_revert_NoFeed() public {
        _fund(escrow, rid, address(0), 1 ether);
        BlockableToken amd = new BlockableToken("AMD", "AMD");
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(amd), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.NoFeed.selector, address(amd)));
        escrow.execute(o, sig);
    }

    function test_swap_revert_NoFeed_forTokenIn() public {
        FeedRegistry r2 = new FeedRegistry(owner);
        vm.prank(owner);
        r2.addFeed(address(nvda), address(nvdaFeed), MAX_AGE);
        RouteEscrow e = new RouteEscrow(address(venue), address(r2), address(usdg), address(0));
        _fund(e, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(e, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.NoFeed.selector, address(0)));
        e.execute(o, sig);
    }

    function test_swap_revert_BadTokenIn() public {
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        _fund(escrow, rid, address(other), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(other), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadTokenIn.selector, address(other)));
        escrow.execute(o, sig);
    }

    function test_swap_revert_BadTokenOut() public {
        _fund(escrow, rid, address(0), 2 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(0), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadTokenOut.selector, address(0)));
        escrow.execute(o, sig);
        o.tokenOut = address(usdg);
        sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadTokenOut.selector, address(usdg)));
        escrow.execute(o, sig);
    }

    function test_swap_revert_BadSlippage() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 1_001);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadSlippage.selector, uint16(1_001)));
        escrow.execute(o, sig);
    }

    /// an order with full slippage (no oracle floor) is refused; the widest allowed is 10 %.
    function test_swap_revert_fullSlippageOrder_andMinOutAboveFloorApplies() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 10_000);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadSlippage.selector, uint16(10_000)));
        escrow.execute(o, sig);
        o.maxSlippageBps = 1_000;
        o.minOut = 11 ether; // above the 10 % oracle floor (9.97 NVDA), below the venue's 11.07
        escrow.execute(o, _sign(escrow, o, signerPk));
        assertGe(nvda.balanceOf(alice), 11 ether);
    }

    function test_swap_revert_BadAnswer() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        nvdaFeed.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadAnswer.selector, address(nvda), int256(0)));
        escrow.execute(o, sig);
        nvdaFeed.set(-1, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadAnswer.selector, address(nvda), int256(-1)));
        escrow.execute(o, sig);
        nvdaFeed.set(180e8, block.timestamp);
        ethFeed.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.BadAnswer.selector, address(0), int256(0)));
        escrow.execute(o, sig);
    }

    function test_swap_revert_StaleFeed() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        uint256 t = block.timestamp;
        // exactly maxAge old: accepted boundary is checked below with a fresh order
        nvdaFeed.set(180e8, t - MAX_AGE - 1);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(nvda), t - MAX_AGE - 1));
        escrow.execute(o, sig);
        nvdaFeed.set(180e8, 0);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(nvda), uint256(0)));
        escrow.execute(o, sig);
        nvdaFeed.set(180e8, t + 1);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(nvda), t + 1));
        escrow.execute(o, sig);
        ethFeed.set(2000e8, t - MAX_AGE - 1);
        nvdaFeed.set(180e8, t);
        vm.expectRevert(abi.encodeWithSelector(RouteEscrow.StaleFeed.selector, address(0), t - MAX_AGE - 1));
        escrow.execute(o, sig);
        // exactly maxAge old is still fresh
        ethFeed.set(2000e8, t - MAX_AGE);
        escrow.execute(o, sig);
        assertGt(nvda.balanceOf(alice), 0);
    }

    function test_swap_weekendStaleThenRetrySucceeds() public {
        _fund(escrow, rid, address(0), 1 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        o.expiry = uint64(T0 + 4 days);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.warp(T0 + 2 days); // feed last updated at T0: stale
        (bool ok,) = address(escrow).call(abi.encodeCall(RouteEscrow.execute, (o, sig)));
        assertFalse(ok);
        nvdaFeed.set(180e8, block.timestamp);
        ethFeed.set(2000e8, block.timestamp);
        escrow.execute(o, sig);
        assertGt(nvda.balanceOf(alice), 0);
    }

    function test_swap_blockedRecipientRevertsCleanly() public {
        _fund(escrow, rid, address(0), 1 ether);
        nvda.setBlocked(alice, true);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 1 ether, 100);
        bytes memory sig = _sign(escrow, o, signerPk);
        vm.expectRevert(abi.encodeWithSelector(BlockableToken.AccountBlocked.selector, alice));
        escrow.execute(o, sig);
        assertEq(escrow.balanceOf(rid, address(0)), 1 ether);
        assertFalse(escrow.isUsed(rid, 0));
        assertEq(address(escrow).balance, 1 ether);
        // the final sweep returns the funds
        RouteEscrow.Order memory s = _order(255, 2, address(0), makeAddr("fallback"), type(uint256).max);
        escrow.execute(s, _sign(escrow, s, signerPk));
        assertEq(makeAddr("fallback").balance, 1 ether);
    }

    // ================================================================== reentrancy (HT-3)

    function test_reentrantToken_cannotRunSameOrderTwice() public {
        ReentrantToken h = new ReentrantToken();
        h.mint(escrow.receiverOf(rid), 10 ether);
        escrow.collect(rid, _tokens(address(h)));
        RouteEscrow.Order memory o = _order(0, 0, address(h), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        h.arm(address(escrow), abi.encodeCall(RouteEscrow.execute, (o, sig)));
        escrow.execute(o, sig);
        assertEq(h.reentryAttempts(), 1);
        assertFalse(h.lastReentrySucceeded(), "reentry blocked");
        assertEq(h.balanceOf(alice), 1 ether);
        assertEq(escrow.balanceOf(rid, address(h)), 9 ether);
    }

    function test_reentrantToken_collectDuringExecuteBlocked() public {
        ReentrantToken h = new ReentrantToken();
        h.mint(escrow.receiverOf(rid), 10 ether);
        escrow.collect(rid, _tokens(address(h)));
        h.mint(escrow.receiverOf(rid), 5 ether);
        RouteEscrow.Order memory o = _order(0, 0, address(h), alice, 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        h.arm(address(escrow), abi.encodeCall(RouteEscrow.collect, (rid, _tokens(address(h)))));
        escrow.execute(o, sig);
        assertFalse(h.lastReentrySucceeded());
        h.disarm();
        escrow.collect(rid, _tokens(address(h)));
        assertEq(escrow.balanceOf(rid, address(h)), 14 ether);
        assertEq(h.balanceOf(address(escrow)), 14 ether);
    }

    function test_reentrantEthRecipient_cannotReplay() public {
        _fund(escrow, rid, address(0), 5 ether);
        ReenterOnReceive r = new ReenterOnReceive();
        RouteEscrow.Order memory o = _order(0, 0, address(0), address(r), 1 ether);
        bytes memory sig = _sign(escrow, o, signerPk);
        r.set(escrow, o, sig);
        escrow.execute(o, sig);
        assertTrue(r.tried());
        assertFalse(r.succeeded());
        assertEq(address(r).balance, 1 ether);
        assertEq(escrow.balanceOf(rid, address(0)), 4 ether);
    }
}

/// @notice Pays the recipient enough and also leaves stock with the caller.
contract DoublePayVenue {
    function swap(address, address tokenOut, uint256, uint256, address recipient) external payable returns (uint256) {
        MockERC20(tokenOut).mint(recipient, 100 ether);
        MockERC20(tokenOut).mint(msg.sender, 1);
        return 100 ether;
    }
}
