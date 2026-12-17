// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {A4Base} from "./A4_Base.sol";

/// @title Residual after the auction fixes: the cheapest way to keep the auction from filling at the market for a
///        week, and what it costs
/// @notice Route: the keeper is silent and the vault is empty when an epoch's auction opens. The attacker donates
///         `MIN_BUDGET` before anyone spends, so the epoch's budget is 0.168 ETH and its lots are `MIN_LOT`; the weekly
///         168 ETH deposit that lands later in the epoch waits for the next one. In the last slots of that epoch the
///         attacker takes the dust lot at the first second of each slot (multiple 2.0, capped at 2x a fill), so the
///         next epoch opens with a reference 2^k times the market and its 1 ETH lots stay above the market until the
///         1 % steps bring it down. Competitive takers (1 % margin) fill every other slot.
contract A4_Residual is A4Base {
    uint256 internal constant DEPOSIT_SLOT = 260; // the weekly deposit lands mid epoch 1
    uint256 internal constant E2 = 336; // first slot of epoch 2
    uint256 internal constant WEEK = 168;

    struct Out {
        uint256 attackerCost; // ETH value the attacker gave up: donation plus PROJ delivered at the market, less ETH got
        uint256 pumpCost; // the pump alone: PROJ delivered at the market less ETH got
        uint256 spentWindow; // ETH the auction spent from the deposit to one week into epoch 2
        uint256 spentE2Week; // ETH the auction spent in the first week of epoch 2
        uint256 closedSlots; // slots of epoch 2 before the first fill at the market
        uint256 refE2; // reference at the first slot of epoch 2
        uint256 mkt;
    }

    function _run(bool donate, uint256 pumps) internal returns (Out memory o) {
        _keeperDrainsEpoch0AndDies();
        o.mkt = _spot();
        if (donate) {
            vm.warp(_slotStart(OPEN_SLOT));
            _fund(attacker, vault.MIN_BUDGET());
            o.attackerCost = vault.MIN_BUDGET();
        }
        for (uint256 s = OPEN_SLOT; s < E2; ++s) {
            vm.warp(_slotStart(s));
            if (s == DEPOSIT_SLOT) _fund(operator, 168 ether);
            if (s >= E2 - pumps) {
                vm.prank(attacker);
                (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
                uint256 cost = req * 1e18 / o.mkt;
                o.pumpCost += cost > lot ? cost - lot : 0;
                if (s >= DEPOSIT_SLOT) o.spentWindow += lot;
                continue;
            }
            (bool f, uint256 l,,) = _takeAtMarket(taker, 100);
            if (f && s >= DEPOSIT_SLOT) o.spentWindow += l;
        }
        o.attackerCost += o.pumpCost;
        vm.warp(_slotStart(E2));
        (,,, o.refE2,) = vault.auction();
        o.closedSlots = type(uint256).max;
        for (uint256 s = E2; s < E2 + 300; ++s) {
            vm.warp(_slotStart(s));
            (bool f, uint256 l,,) = _takeAtMarket(taker, 100);
            if (!f) continue;
            if (o.closedSlots == type(uint256).max) o.closedSlots = s - E2;
            if (s < E2 + WEEK) {
                o.spentE2Week += l;
                o.spentWindow += l;
            }
        }
    }

    function _log(string memory name, Out memory o) internal {
        emit log(name);
        emit log_named_decimal_uint("  reference at epoch 2 / market   ", o.refE2 * 1e18 / o.mkt, 18);
        emit log_named_uint("  epoch 2 slots before a fill     ", o.closedSlots);
        emit log_named_decimal_uint("  ETH spent, epoch 2 first week   ", o.spentE2Week, 18);
        emit log_named_decimal_uint("  ETH spent, deposit to E2 + 7d   ", o.spentWindow, 18);
        emit log_named_decimal_uint("  attacker cost incl. donation    ", o.attackerCost, 18);
        emit log_named_decimal_uint("  attacker cost, pump only        ", o.pumpCost, 18);
    }

    /// @notice No attack: the deposit is spent from the slot it lands in, and epoch 2 fills from its first slot.
    function test_residual_control_noAttack() public {
        Out memory o = _run(false, 0);
        _log("control, no attack", o);
        assertEq(o.closedSlots, 0);
        assertApproxEqAbs(o.spentWindow, 168 ether, 1 ether, "the whole deposit within the window");
    }

    /// @notice The donation alone: the deposit waits for epoch 2 (dust lots meanwhile), then fills at once.
    function test_residual_donationOnly_delaysToTheNextEpoch() public {
        Out memory o = _run(true, 0);
        _log("donation of MIN_BUDGET only", o);
        assertEq(o.closedSlots, 0, "epoch 2 fills from its first slot");
        assertGt(o.spentE2Week, 167 ether, "a full week of 1 ETH lots in epoch 2");
    }

    /// @notice Donation plus four capped doublings in the last four slots of the dust epoch: epoch 2 stays above the
    ///         market for more than seven days. The pump costs about 0.026 ETH, under one 1 ETH lot.
    function test_residual_donationAndFourDoublings_shutsAWeek() public {
        Out memory o = _run(true, 4);
        _log("donation of MIN_BUDGET and 4 doublings", o);
        assertGt(o.refE2, o.mkt * 15, "about 16x the market");
        assertLt(o.refE2, o.mkt * 16);
        assertGt(o.closedSlots, WEEK, "no fill at the market for over seven days");
        assertEq(o.spentE2Week, 0, "nothing spent in epoch 2's first week");
        assertLt(o.pumpCost, 0.03 ether, "pump under 0.03 ETH");
        assertLt(o.attackerCost, 1 ether, "under one lot even counting the whole donation as lost");
    }

    /// @notice Three doublings are not enough for a week.
    function test_residual_threeDoublings_underAWeek() public {
        Out memory o = _run(true, 3);
        _log("donation of MIN_BUDGET and 3 doublings", o);
        assertLt(o.closedSlots, WEEK);
    }
}
