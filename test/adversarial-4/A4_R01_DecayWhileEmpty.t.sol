// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BuybackVault} from "../../src/BuybackVault.sol";
import {A4Base} from "./A4_Base.sol";

/// @title R4-01 regression: the reference steps only in slots that offered a lot of at least MIN_LOT
/// @notice The attack let the reference fall 1 % an hour while the vault was empty (or held dust), so the first
///         real lots after a refill started far under the market. A slot now steps the reference only when the
///         balance recorded at the last checkpoint gave it a lot of at least `MIN_LOT`; the refill itself is a
///         checkpoint, so the lots after it start from the reference the empty month left untouched.
contract A4_R01_DecayWhileEmpty is A4Base {
    /// @notice One month with an empty vault and a silent keeper, then a 168 ETH deposit: the reference is the
    ///         keeper's last rate and competitive takers fill every slot within their 1 % margin of the market.
    function test_R4_01_emptyVault_refHolds_refillFillsAtMarket() public {
        uint256 ref0 = _keeperDrainsEpoch0AndDies();
        uint256 opensAt = _slotStart(OPEN_SLOT);

        for (uint256 d; d < 30; ++d) {
            vm.warp(opensAt + d * 24 * H + 30 minutes);
            (bool open,, uint256 lot, uint256 r,) = vault.auction();
            assertFalse(open, "closed: nothing to sell");
            assertEq(lot, 0);
            assertEq(r, ref0, "no lot, no step");
        }

        uint256 gap = 720;
        vm.warp(opensAt + gap * H);
        (,,, uint256 refNow,) = vault.auction();
        emit log_named_decimal_uint("reference after the keeper's last fill ", ref0, 18);
        emit log_named_decimal_uint("reference after 720 slots with no lot  ", refNow, 18);
        assertEq(refNow, ref0, "720 slots with no lot left it where it was");

        _fund(operator, 168 ether);
        assertEq(vault.refRate(), ref0, "the deposit's checkpoint stored no step");
        uint256 lost;
        uint256 fills;
        for (uint256 h; h < 24; ++h) {
            vm.warp(opensAt + (gap + h) * H);
            (bool f, uint256 lot, uint256 req, uint256 mkt) = _takeAtMarket(taker, 100);
            if (!f) continue;
            ++fills;
            lost += _shortfall(lot, req, mkt);
            assertGe(req * 1e18 / lot, mkt * 98 / 100, "every lot within the taker margin");
        }
        emit log_named_uint("lots filled in 24 slots               ", fills);
        emit log_named_decimal_uint("ETH value lost against the market     ", lost, 18);
        assertEq(fills, 24, "competition present in every slot");
        assertLt(lost, 24 ether * 120 / BPS, "about the 1 % taker margin, not 8 ETH");
    }

    /// @notice Control: the same keeper death, but the deposit is there when the auction opens. Competitive takers
    ///         fill within about 1 % of the market and nothing is lost beyond their margin.
    function test_R4_01_control_noEmptyGap_fillsAtMarket() public {
        _keeperDrainsEpoch0AndDies();
        uint256 opensAt = _slotStart(OPEN_SLOT);
        vm.warp(opensAt);
        _fund(operator, 168 ether);
        uint256 lost;
        for (uint256 h; h < 24; ++h) {
            vm.warp(opensAt + h * H);
            (bool f, uint256 lot, uint256 req, uint256 mkt) = _takeAtMarket(taker, 100);
            assertTrue(f);
            lost += _shortfall(lot, req, mkt);
        }
        emit log_named_decimal_uint("ETH value lost over 24 fills (margin) ", lost, 18);
        assertLt(lost, 24 ether * 120 / BPS, "about the 1 % taker margin");
    }

    /// @notice The dust variant: a 168 wei top-up is no budget (under `MIN_BUDGET`), so it offers no lot, no slot
    ///         steps the reference, and the weekly deposit opens 1 ETH lots in the same epoch at the market.
    function test_R4_01b_dustTopUp_isNoBudget_noStep() public {
        uint256 ref0 = _keeperDrainsEpoch0AndDies();
        uint256 opensAt = _slotStart(OPEN_SLOT);
        vm.warp(opensAt + H - 1);
        _fund(attacker, 168);
        vm.prank(attacker);
        vm.expectRevert(BuybackVault.NothingToSpend.selector);
        vault.take(type(uint256).max, 0);
        (bool open,, uint256 lot,,) = vault.auction();
        assertFalse(open);
        assertEq(lot, 0, "168 wei is no budget");

        // one wei under the minimum budget is still none; the minimum itself is one
        uint256 snap = vm.snapshotState();
        _fund(attacker, vault.MIN_BUDGET() - 169);
        (,, lot,,) = vault.auction();
        assertEq(lot, 0, "MIN_BUDGET - 1");
        _fund(attacker, 1);
        (,, lot,,) = vault.auction();
        assertEq(lot, vault.MIN_LOT(), "MIN_BUDGET gives MIN_LOT lots");
        vm.revertToState(snap); // back to the 168 wei vault

        vm.warp(opensAt + 30 * H);
        (,,, uint256 refNow,) = vault.auction();
        assertEq(refNow, ref0, "30 slots of dust or nothing: no step");
        _fund(operator, 168 ether);
        (bool f, uint256 lot2, uint256 req2, uint256 mkt) = _takeAtMarket(taker, 100);
        assertTrue(f);
        assertEq(lot2, 1 ether + 1, "the deposit and the dust are this epoch's budget at once");
        emit log_named_decimal_uint("paid rate of the first real lot       ", req2 * 1e18 / lot2, 18);
        assertGe(req2 * 1e18 / lot2, mkt * 98 / 100, "at the market");
    }
}
