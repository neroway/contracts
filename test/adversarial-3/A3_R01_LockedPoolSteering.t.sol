// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {AdvVenueBase} from "../adversarial/AdvUtils.sol";
import {MockV3Pool} from "../utils/MockV3.sol";
import {LockableV3Pool, LockSteerer, UninitialisedV3Pool} from "./A3_Utils.sol";

/// @title R3-01 regression: a submitter can no longer disable the better pools by choosing the calling context
/// @notice The attack submitted a signed order from inside a `PoolManager.unlock` callback (every v4 quote failed
///         with AlreadyUnlocked) and from inside a zero-amount v3 `flash` (that pool's quote failed with LOK), so the
///         venue skipped the honest pools and filled through the attacker's pool at the signed floor. The venue now
///         refuses the whole swap in either context (`LockedContext`) instead of skipping: the order stays unused
///         and an honest submission still fills through the best pool.
contract A3_R01_LockedPoolSteering is AdvVenueBase {
    uint256 internal constant AMOUNT = 10 ether;
    uint16 internal constant SLIP = 300; // 3 %, a plausible DCA tolerance for an order signed weeks ahead

    bytes32 internal rid;
    MockV3Pool internal attackerPool;
    LockSteerer internal steerer;
    address internal attacker = makeAddr("attacker");

    function setUp() public override {
        super.setUp();
        rid = _routeId(signer, salt);
        _fund(esc, rid, address(0), AMOUNT);

        // The attacker owns a v3 candidate (fee 100, WETH side), priced so that AMOUNT pays 0.05 % over the
        // oracle floor. Nobody would route through it: the honest v4 pool pays about 2.4 % more.
        uint256 floor = esc.oracleMinimum(address(0), address(nvda), AMOUNT, SLIP);
        uint256 target = floor * 10_005 / 10_000;
        attackerPool = new MockV3Pool(address(weth), address(nvda), 100, _sqrtFor(target), 1e20);
        nvda.mint(address(attackerPool), 1_000e18);
        v3f.setPool(address(weth), address(nvda), 100, address(attackerPool));

        vm.prank(attacker);
        steerer = new LockSteerer(pm, esc);
    }

    /// @dev sqrtPriceX96 of a WETH/NVDA pool that pays `out` NVDA for AMOUNT WETH (before the pool fee).
    function _sqrtFor(uint256 out) internal view returns (uint160) {
        return address(weth) < address(nvda) ? _sqrt(out, AMOUNT) : _sqrt(AMOUNT, out);
    }

    function _signedOrder() internal view returns (RouteEscrow.Order memory o, bytes memory sig) {
        o = _swapOrder(0, address(0), address(nvda), AMOUNT, SLIP);
        o.relayerFee = 0.001 ether;
        o.amount = AMOUNT - o.relayerFee;
        sig = _sign(esc, o, signerPk);
    }

    /// @notice Control: an honest relayer's submission fills through the honest v4 pool.
    function test_R3_01_control_honestSubmissionUsesBestPool() public {
        (RouteEscrow.Order memory o, bytes memory sig) = _signedOrder();
        uint256 before = nvda.balanceOf(alice);
        vm.prank(relayer);
        esc.execute(o, sig);
        uint256 got = nvda.balanceOf(alice) - before;
        uint256 floor = esc.oracleMinimum(address(0), address(nvda), o.amount, SLIP);
        emit log_named_decimal_uint("honest fill, NVDA to user", got, 18);
        emit log_named_decimal_uint("oracle floor, NVDA       ", floor, 18);
        assertEq(weth.balanceOf(address(attackerPool)), 0, "attacker pool not used");
        assertGt(got, floor * 102 / 100, "honest pool pays well above the floor");
    }

    /// @notice Attack from inside a PoolManager unlock: refused, the order stays unused, then fills honestly.
    function test_R3_01_attack_submitInsideUnlock_reverts() public {
        (RouteEscrow.Order memory o, bytes memory sig) = _signedOrder();
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.LockedContext.selector, address(0)));
        steerer.run(o, sig, true, new address[](0));
        assertFalse(esc.isUsed(rid, 0), "order unused");
        assertEq(weth.balanceOf(address(attackerPool)), 0, "attacker pool untouched");
        assertEq(address(steerer).balance, 0, "no relayer fee for the attacker");

        uint256 floor = esc.oracleMinimum(address(0), address(nvda), o.amount, SLIP);
        vm.prank(relayer);
        esc.execute(o, sig);
        assertGt(nvda.balanceOf(alice), floor * 102 / 100, "the honest fill, well above the floor");
        assertEq(weth.balanceOf(address(attackerPool)), 0);
    }

    /// @notice The honest pool is v3 and locked by a nested flash, inside an unlock: refused as well.
    function test_R3_01_attack_lockV3ByFlashAndV4ByUnlock_reverts() public {
        LockableV3Pool honestV3 = _honestV3();
        (RouteEscrow.Order memory o, bytes memory sig) = _signedOrder();
        address[] memory locks = new address[](1);
        locks[0] = address(honestV3);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.LockedContext.selector, address(0)));
        steerer.run(o, sig, true, locks);
        assertFalse(esc.isUsed(rid, 0));
    }

    /// @notice The v3 flash lock alone, outside any unlock: refused with the locked pool named.
    function test_R3_01_attack_lockV3ByFlashOnly_reverts() public {
        LockableV3Pool honestV3 = _honestV3();
        (RouteEscrow.Order memory o, bytes memory sig) = _signedOrder();
        address[] memory locks = new address[](1);
        locks[0] = address(honestV3);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(StockVenue.LockedContext.selector, address(honestV3)));
        steerer.run(o, sig, false, locks);
        assertFalse(esc.isUsed(rid, 0));
        // honest submission: the honest v3 pool is the best and fills
        vm.prank(relayer);
        esc.execute(o, sig);
        assertEq(weth.balanceOf(address(honestV3)), o.amount, "honest v3 pool used");
        assertEq(weth.balanceOf(address(attackerPool)), 0);
    }

    /// @notice A v3 pool that was created but never initialised reads `unlocked == false`; it is skipped and does
    ///         not turn the lock check into a way to block every swap of the stock.
    function test_R3_01_uninitialisedV3Pool_isSkippedNotLocked() public {
        UninitialisedV3Pool raw = new UninitialisedV3Pool();
        v3f.setPool(address(weth), address(nvda), 10_000, address(raw));
        (RouteEscrow.Order memory o, bytes memory sig) = _signedOrder();
        vm.prank(relayer);
        esc.execute(o, sig);
        assertTrue(esc.isUsed(rid, 0));
    }

    function _honestV3() internal returns (LockableV3Pool honestV3) {
        // an honest v3 pool at the fair price, fee 0.05 %, deep enough for the order
        honestV3 = new LockableV3Pool(address(weth), address(nvda), 500, _sqrtFor(AMOUNT * 2000 / 180), 1e24);
        nvda.mint(address(honestV3), 10_000e18);
        v3f.setPool(address(weth), address(nvda), 500, address(honestV3));
        StockVenue.Candidate memory c = sv.bestPool(address(0), address(nvda), AMOUNT - 0.001 ether, 0);
        assertEq(c.v3Pool, address(honestV3), "honest v3 pool is the best candidate");
    }
}
