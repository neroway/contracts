// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BuybackVault} from "../../src/BuybackVault.sol";
import {A4Base} from "./A4_Base.sol";

/// @title R4-02 regression: no donation makes dust the epoch budget, and a pump costs real ETH
/// @notice The attack topped an empty vault up to 168 wei, took first, and doubled the reference every slot with
///         1 wei lots for under 3 PROJ. A balance under `MIN_BUDGET` (168 x `MIN_LOT`) is now no budget and offers
///         no lot, a fill raises the reference by at most 2x, and the smallest lot is `MIN_LOT`, so each doubling
///         costs at least `MIN_LOT` x (2^(k+1) - 1) in ETH value.
contract A4_R02_DustLotRefPump is A4Base {
    function test_R4_02_dustDonation_noLot_noPump_depositFillsAtMarket() public {
        uint256 ref0 = _keeperDrainsEpoch0AndDies();
        uint256 opensAt = _slotStart(OPEN_SLOT);

        vm.warp(opensAt);
        _fund(attacker, 168);
        for (uint256 i; i < 50; ++i) {
            vm.warp(opensAt + i * H);
            vm.prank(attacker);
            vm.expectRevert(BuybackVault.NothingToSpend.selector);
            vault.take(type(uint256).max, 0);
        }
        assertEq(vault.refRate(), ref0, "no fill, no pump");

        // the weekly script sends 168 ETH in epoch 1: the dust was no budget, so 1 ETH lots open at once
        vm.warp(opensAt + 60 * H);
        _fund(operator, 168 ether);
        (bool f, uint256 lot, uint256 req, uint256 mkt) = _takeAtMarket(taker, 100);
        assertTrue(f, "filled in the first slot after the deposit");
        assertEq(lot, 1 ether + 1, "budget 168 ETH + 168 wei");
        assertGe(req * 1e18 / lot, mkt * 98 / 100, "at the market");
    }

    /// @notice The cheapest budget that has lots, `MIN_BUDGET`: ten doublings at the first second of ten slots cost
    ///         about 2 ETH of value (against 3 PROJ for fifty before), and the reference never rises more than 2x a fill.
    function test_R4_02_minimumBudgetPump_costDoublesEverySlot() public {
        uint256 ref0 = _keeperDrainsEpoch0AndDies();
        uint256 mkt = _spot();
        uint256 opensAt = _slotStart(OPEN_SLOT);
        vm.warp(opensAt);
        vm.deal(attacker, 1 ether);
        _fund(attacker, vault.MIN_BUDGET());
        uint256 cost;
        uint256 got;
        uint256 prev = ref0;
        for (uint256 i; i < 10; ++i) {
            vm.warp(opensAt + i * H);
            vm.prank(attacker);
            (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
            assertEq(lot, vault.MIN_LOT());
            assertLe(vault.refRate(), 2 * prev, "at most 2x per fill");
            prev = vault.refRate();
            cost += req;
            got += lot;
        }
        uint256 costEth = cost * 1e18 / mkt;
        emit log_named_decimal_uint("reference after ten doublings        ", vault.refRate(), 18);
        emit log_named_decimal_uint("ETH received                         ", got, 18);
        emit log_named_decimal_uint("ETH value of PROJ burned             ", costEth, 18);
        assertEq(vault.refRate(), ref0 << 10, "exactly 2^10");
        assertGt(costEth - got, 1.9 ether, "about 2 ETH net for 2^10, doubling with every further slot");
    }

    /// @notice Control: with normal lots the same pump costs the attacker real money (it overpays 2x on every
    ///         lot and the cost doubles each slot). Ten doublings cost about 2000 ETH worth of PROJ.
    function test_R4_02_control_normalLotsPumpIsExpensive() public {
        _keeperDrainsEpoch0AndDies();
        uint256 mkt = _spot();
        uint256 opensAt = _slotStart(OPEN_SLOT);
        vm.warp(opensAt);
        _fund(operator, 168 ether);
        uint256 cost;
        uint256 got;
        for (uint256 i; i < 10; ++i) {
            vm.warp(opensAt + i * H);
            vm.prank(attacker);
            (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
            cost += req;
            got += lot;
        }
        uint256 costEth = cost * 1e18 / mkt;
        emit log_named_decimal_uint("ETH received               ", got, 18);
        emit log_named_decimal_uint("ETH value of PROJ burned   ", costEth, 18);
        assertGt(costEth, 1500 ether);
    }
}
