// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {BuybackVault} from "../../src/BuybackVault.sol";
import {A4Base} from "./A4_Base.sol";

/// @notice Regressions for R4-03 (Low) and the Info findings R4-04 to R4-06.
contract A4_R03_LowInfo is A4Base {
    using stdStorage for StdStorage;

    // ------------------------------------------------------------------ R4-03 the reference never reaches zero

    /// @notice The decay that took the reference to 1 is gone (no lot, no step). At a reference of 1 the fill floor
    ///         now rounds up to 1 and the post-fill reference has a floor of 1: a 3 ETH lot taken at the end of the
    ///         slot for 2 raw tokens leaves the reference at 1 and the auction open.
    function test_R4_03_refNeverReachesZero() public {
        uint256 ref0 = _keeperDrainsEpoch0AndDies();
        uint256 s = OPEN_SLOT + 5000;
        vm.warp(_slotStart(s));
        (,,, uint256 r,) = vault.auction();
        assertEq(r, ref0, "5000 slots with no lot: no step");

        stdstore.target(address(vault)).sig("refRate()").checked_write(uint256(1));
        _fund(operator, 504 ether); // lot 3 ETH
        vm.warp(_slotStart(s) + H - 1);
        (bool open,, uint256 lot,, uint256 req) = vault.auction();
        assertTrue(open);
        assertEq(lot, 3 ether);
        assertEq(req, 2, "3 ETH for 2 raw tokens");
        vm.prank(attacker);
        vault.take(type(uint256).max, 0);
        assertEq(vault.refRate(), 1, "BB-7: floor of one");
        vm.warp(_slotStart(s + 1));
        (open,,,,) = vault.auction();
        assertTrue(open, "the auction stays open");
        vm.prank(taker);
        vault.take(type(uint256).max, 0);
        assertGe(vault.refRate(), 1);
    }

    // ------------------------------------------------------------------ R4-04 keeper liveness with dust

    /// @notice A dust balance is nothing to spend: the keeper's call returns (0, 0) and records liveness, so a
    ///         returning keeper closes the auction. Once the weekly deposit lands it buys the full chunk.
    function test_R4_04_keeperRecordsLivenessWithADustBalance() public {
        uint256 ref0 = _keeperDrainsEpoch0AndDies();
        uint256 opensAt = _slotStart(OPEN_SLOT);
        vm.warp(opensAt);
        _fund(attacker, 168);
        vm.prank(attacker);
        vm.expectRevert(BuybackVault.NothingToSpend.selector);
        vault.take(type(uint256).max, 0);
        vm.warp(opensAt + H + 1);
        vm.prank(keeper);
        (uint256 e0, uint256 b0) = vault.buyback(0);
        assertEq(e0, 0);
        assertEq(b0, 0);
        assertEq(vault.lastKeeperActivity(), block.timestamp, "liveness recorded");
        assertEq(vault.refRate(), ref0, "a dust call leaves the reference");
        (bool open,,,,) = vault.auction();
        assertFalse(open, "the keeper is back: the auction is closed");
        _fund(operator, 168 ether);
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, 1 ether + 1, "the deposit and the dust are this epoch's budget");
    }

    /// @notice A chunk under `MIN_LOT` is not bought (no 2 wei chunk sets a half-market reference); a chunk of
    ///         exactly `MIN_LOT` is, at about the market less the pool fee.
    function test_R4_04b_tinyKeeperChunk_isNotBought() public {
        uint256 ref0 = _keeperDrainsEpoch0AndDies();
        vm.warp(_slotStart(200));
        _fund(operator, 336);
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, 0, "2 wei chunk: nothing to spend");
        assertEq(vault.refRate(), ref0);
        _fund(operator, vault.MIN_BUDGET() - 336);
        vm.prank(keeper);
        (e,) = vault.buyback(0);
        assertEq(e, vault.MIN_LOT(), "MIN_BUDGET gives a MIN_LOT chunk");
        emit log_named_decimal_uint("market                         ", _spot(), 18);
        emit log_named_decimal_uint("reference from a MIN_LOT chunk ", vault.refRate(), 18);
        assertGt(vault.refRate(), _spot() * 99 / 100, "within the pool fee of the market");
    }

    // ------------------------------------------------------------------ R4-05 the rise per fill is capped at 2x

    /// @notice With a 1 wei lot and a reference of 1 the paid rate was 2e18. Lots are now at least `MIN_LOT` and a
    ///         fill raises the reference by at most `AUCTION_START_BPS / BPS`, rounded up: 1 becomes 2, then 4.
    function test_R4_05_riseCappedAtTwoX() public {
        _keeperDrainsEpoch0AndDies();
        uint256 s = OPEN_SLOT + 5000;
        vm.warp(_slotStart(s));
        _fund(attacker, 168);
        vm.prank(attacker);
        vm.expectRevert(BuybackVault.NothingToSpend.selector);
        vault.take(type(uint256).max, 0);

        stdstore.target(address(vault)).sig("refRate()").checked_write(uint256(1));
        vm.deal(attacker, 1 ether);
        _fund(attacker, vault.MIN_BUDGET());
        vm.prank(attacker);
        (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
        assertEq(lot, vault.MIN_LOT() + 1, "MIN_BUDGET plus the 168 wei");
        assertEq(req, 2);
        assertEq(vault.refRate(), 2, "2x, not 2e18x");
        vm.warp(_slotStart(s + 1));
        vm.prank(attacker);
        vault.take(type(uint256).max, 0);
        assertEq(vault.refRate(), 4);
    }

    // ------------------------------------------------------------------ R4-06 the taker's lot floor

    /// @notice A take signed in the last slot of an epoch that lands in the first slot of the next, where the fresh
    ///         lot is smaller, is refused by the taker's `minLot` instead of paying twice the agreed rate.
    function test_R4_06_delayedTake_refusedByMinLot() public {
        _fund(operator, 168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        _moveSpotTo(1000e18);
        for (uint256 sl = 72; sl < 167; ++sl) {
            vm.warp(_slotStart(sl));
            (bool f,,,) = _takeAtMarket(taker, 100);
            assertTrue(f);
        }
        vm.warp(_slotStart(167) + 40 minutes);
        (,, uint256 lotSeen,, uint256 reqSeen) = vault.auction();
        address victim = makeAddr("victim");
        proj.mint(victim, 1e30);
        vm.prank(victim);
        proj.approve(address(vault), type(uint256).max);
        vm.warp(_slotStart(168));
        (,, uint256 lotNow,,) = vault.auction();
        assertLt(lotNow, lotSeen / 2, "the fresh epoch's lot is smaller");
        uint256 vaultEth = address(vault).balance;
        vm.prank(victim);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.LotBelowMinimum.selector, lotNow, lotSeen));
        vault.take(reqSeen, lotSeen);
        assertEq(address(vault).balance, vaultEth, "nothing paid");
        assertEq(proj.balanceOf(victim), 1e30, "nothing taken");
    }
}
