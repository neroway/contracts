// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {EscrowHandler} from "./EscrowHandler.sol";
import {VaultHandler} from "./VaultHandler.sol";

/// @notice Invariants AC, AU, TM, RC, ST, FR, HT, RL from contracts/INVARIANTS.md over the RouteEscrow handler, plus a
///         deterministic deep run.
contract EscrowInvariantTest is StdInvariant, Test {
    EscrowHandler h;

    function setUp() public {
        h = new EscrowHandler();
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](30);
        uint256 n;
        // weights by repetition
        sel[n++] = h.fundReceiver.selector;
        sel[n++] = h.fundReceiver.selector;
        sel[n++] = h.fundReceiver.selector;
        sel[n++] = h.collect.selector;
        sel[n++] = h.collect.selector;
        sel[n++] = h.collect.selector;
        sel[n++] = h.execute.selector;
        sel[n++] = h.execute.selector;
        sel[n++] = h.execute.selector;
        sel[n++] = h.execute.selector;
        sel[n++] = h.execute.selector;
        sel[n++] = h.retryPending.selector;
        sel[n++] = h.retryPending.selector;
        sel[n++] = h.invalidate.selector;
        sel[n++] = h.tamper.selector;
        sel[n++] = h.crossDomain.selector;
        sel[n++] = h.donate.selector;
        sel[n++] = h.warp.selector;
        sel[n++] = h.warp.selector;
        sel[n++] = h.feedUpdate.selector;
        sel[n++] = h.feedUpdate.selector;
        sel[n++] = h.heal.selector;
        sel[n++] = h.heal.selector;
        sel[n++] = h.setVenueMode.selector;
        sel[n++] = h.toggleBlock.selector;
        sel[n++] = h.toggleFalse.selector;
        sel[n++] = h.reentrantExecute.selector;
        sel[n++] = h.noVenueAndRegistry.selector;
        sel[n++] = h.rescue.selector;
        sel[n++] = h.rescue.selector;
        assembly ("memory-safe") {
            mstore(sel, n)
        }
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    // ------------------------------------------------------------------ invariants

    /// AC-1: the escrow holds at least the sum of route balances; equal once direct donations are counted.
    function invariant_AC1_escrowCoversRoutes() public view {
        RouteEscrow e = h.escrow();
        for (uint256 t; t < h.tokenCount(); ++t) {
            address tok = h.tokenAt(t);
            uint256 sum;
            for (uint256 r; r < h.nRoutes(); ++r) sum += e.balanceOf(h.routeId(r), tok);
            uint256 held = tok == address(0) ? address(e).balance : _bal(tok, address(e));
            assertEq(held, sum + h.donated(tok), "AC-1");
        }
    }

    /// AC-2, AC-3, AC-4: every route balance equals what collect credited minus what execute debited.
    function invariant_AC_ledger() public view {
        RouteEscrow e = h.escrow();
        for (uint256 r; r < h.nRoutes(); ++r) {
            for (uint256 t; t < h.tokenCount(); ++t) {
                address tok = h.tokenAt(t);
                assertEq(e.balanceOf(h.routeId(r), tok), h.credited(r, tok) - h.debited(r, tok), "ledger");
            }
        }
    }

    /// RC-4 and RC-2: everything sent to a receiver was pushed to the escrow or still sits in the receiver.
    function invariant_RC4_receiverFundsReachRoute() public view {
        RouteEscrow e = h.escrow();
        for (uint256 r; r < h.nRoutes(); ++r) {
            address rc = e.receiverOf(h.routeId(r));
            for (uint256 t; t < h.tokenCount(); ++t) {
                address tok = h.tokenAt(t);
                uint256 held = tok == address(0) ? rc.balance : _bal(tok, rc);
                assertEq(h.sentToReceiver(r, tok), h.pushed(r, tok) + held, "RC-4");
            }
        }
    }

    /// RC-1: the receiver address never changes.
    function invariant_RC1_receiverAddressStable() public view {
        RouteEscrow e = h.escrow();
        for (uint256 r; r < h.nRoutes(); ++r) assertEq(e.receiverOf(h.routeId(r)), h.receivers0(r), "RC-1");
    }

    /// ST-1: the escrow never holds a stock token.
    function invariant_ST1_noStockInEscrow() public view {
        assertEq(IERC20(h.stockAt(0)).balanceOf(address(h.escrow())), 0, "ST-1 NVDA");
        assertEq(IERC20(h.stockAt(1)).balanceOf(address(h.escrow())), 0, "ST-1 SPY");
    }

    /// FR-1: feeds set at deployment never change.
    function invariant_FR1_feedsFixed() public view {
        assertTrue(h.feedUnchanged(), "FR-1");
    }

    /// Every per-action check (AC-2..4, AU-1..4, TM-1..2, RC-3, ST-2..4, HT-1..3, RL-1..2, FR-2).
    function invariant_noHandlerViolation() public view {
        assertFalse(h.anyViolation(), h.lastViolation());
    }

    function _bal(address tok, address who) internal view returns (uint256) {
        (bool ok, bytes memory ret) = tok.staticcall(abi.encodeWithSelector(IERC20.balanceOf.selector, who));
        require(ok);
        return abi.decode(ret, (uint256));
    }

    // ------------------------------------------------------------------ deterministic deep run

    function test_deepRun_escrow() public {
        uint256 steps = vm.envOr("DEEP_STEPS", uint256(6000));
        bytes32 seed = keccak256("neroway-deep-run");
        for (uint256 i; i < steps; ++i) {
            seed = keccak256(abi.encode(seed, i));
            uint256 s = uint256(seed);
            uint256 a = s % 100;
            uint256 x = s >> 8;
            uint256 y = uint256(keccak256(abi.encode(seed, 1)));
            uint256 z = uint256(keccak256(abi.encode(seed, 2)));
            if (a < 14) h.fundReceiver(x, y, z);
            else if (a < 26) h.collect(x, y);
            else if (a < 46) h.execute(x, y, z, x >> 64, y >> 64, z >> 64, s >> 128);
            else if (a < 50) h.rescue(x, y, z, x >> 64, y >> 64);
            else if (a < 60) h.retryPending(x);
            else if (a < 63) h.invalidate(x, y);
            else if (a < 66) h.tamper(x, y);
            else if (a < 68) h.crossDomain(x, y);
            else if (a < 70) h.donate(x, y);
            else if (a < 77) h.warp(x % 6 hours);
            else if (a < 81) h.feedUpdate(x, y, z);
            else if (a < 88) h.heal(x);
            else if (a < 90) h.setVenueMode(x % 3 == 0 ? x : 0);
            else if (a < 92) h.toggleBlock(x);
            else if (a < 93) h.toggleFalse();
            else if (a < 97) h.reentrantExecute(x, y, z);
            else h.noVenueAndRegistry(x, y);
        }
        invariant_AC1_escrowCoversRoutes();
        invariant_AC_ledger();
        invariant_RC4_receiverFundsReachRoute();
        invariant_RC1_receiverAddressStable();
        invariant_ST1_noStockInEscrow();
        invariant_FR1_feedsFixed();
        invariant_noHandlerViolation();

        console2.log("steps", steps);
        console2.log("collect ok / reverted", h.nCollect(), h.nCollectRevert());
        console2.log("executed send / sweep / swap", h.nSend(), h.nSweep(), h.nSwap());
        console2.log("failed / failed-then-retried", h.nFail(), h.nRetried());
        console2.log("invalidations / tampered / cross-domain", h.nInvalidate(), h.nTamper(), h.nCross());
        console2.log("reentry tries / route-to-route / donations", h.nReentry(), h.nRouteToRoute(), h.nDonate());
        console2.log("stock refused / false refused / feed rejected", h.nStockRefused(), h.nFalseRejected(), h.nFeedRejected());
        console2.log("no-venue rejections / registry probes / pending left", h.nNoVenue(), h.nFR(), h.pendingCount());
        console2.log("rescues / rescue refused / to receiver refused", h.nRescue(), h.nRescueRefused(), h.nRescueToReceiverRefused());
        console2.log("whole balance refused for send or swap", h.nWholeRefused());

        assertGt(h.nSend(), 50, "sends");
        assertGt(h.nSweep(), 20, "sweeps");
        assertGt(h.nSwap(), 20, "swaps");
        assertGt(h.nRetried(), 10, "failed then retried");
        assertGt(h.nCollect(), 100, "collects");
        assertGt(h.nInvalidate(), 10, "invalidations");
        assertGt(h.nReentry(), 10, "reentry attempts");
        assertGt(h.nStockRefused(), 0, "stock refused");
        assertGt(h.nFeedRejected(), 0, "bad feed rejected");
        assertGt(h.nRouteToRoute(), 0, "route to route");
        assertGt(h.nRescue(), 20, "rescues");
        assertGt(h.nRescueRefused(), 0, "collectable token refused by rescue");
        assertGt(h.nRescueToReceiverRefused(), 0, "rescue to a Receiver refused");
        assertGt(h.nWholeRefused(), 0, "whole balance refused for send or swap");
    }
}

/// @notice BB-1 to BB-7 over the BuybackVault handler with the real v4 PoolManager, plus a deep run.
contract VaultInvariantTest is StdInvariant, Test {
    VaultHandler v;

    function setUp() public {
        v = new VaultHandler();
        targetContract(address(v));
        bytes4[] memory sel = new bytes4[](22);
        uint256 n;
        sel[n++] = v.dust.selector;
        sel[n++] = v.minLotEdge.selector;
        sel[n++] = v.forceEth.selector;
        sel[n++] = v.poke.selector;
        sel[n++] = v.fund.selector;
        sel[n++] = v.fund.selector;
        sel[n++] = v.warp.selector;
        sel[n++] = v.warp.selector;
        sel[n++] = v.trade.selector;
        sel[n++] = v.donate.selector;
        sel[n++] = v.buyback.selector;
        sel[n++] = v.buyback.selector;
        sel[n++] = v.buyback.selector;
        sel[n++] = v.adminAttempts.selector;
        sel[n++] = v.ownerResetsKeeper.selector;
        sel[n++] = v.longSilence.selector;
        sel[n++] = v.sandwich.selector;
        sel[n++] = v.take.selector;
        sel[n++] = v.take.selector;
        assembly ("memory-safe") {
            mstore(sel, n)
        }
        targetSelector(FuzzSelector({addr: address(v), selectors: sel}));
    }

    function invariant_BB_noViolation() public view {
        assertFalse(v.anyViolation(), v.lastViolation());
    }

    /// BB-1 as conservation: every wei funded is still in the vault, was keeper swap input or was an auction lot.
    function invariant_BB1_ethConserved() public view {
        assertEq(address(v.vault()).balance + v.totalEthIn() + v.totalLots(), v.totalFunded(), "BB-1");
    }

    /// BB-2: the vault holds no project tokens after any keeper buyback, and dead got bought plus donated plus
    /// every auction delivery.
    function invariant_BB2_nothingKept() public view {
        if (v.nKeeperBuy() > 0) {
            assertEq(v.totalBurned(), v.totalBought() + (v.totalDonated() - v.proj().balanceOf(address(v.vault()))), "BB-2");
        }
        assertEq(v.proj().balanceOf(0x000000000000000000000000000000000000dEaD), v.totalBurned() + v.totalAuctionTokens(), "BB-2 dead");
    }

    /// BB-3: spent never exceeds the epoch budget.
    function invariant_BB3_budget() public view {
        assertLe(v.vault().epochSpent(), v.vault().epochBudget(), "BB-3");
    }

    /// BB-4: token and pool never change after they are set.
    function invariant_BB4_tokenFixed() public view {
        assertTrue(v.poolUnchanged(), "BB-4");
    }

    function test_deepRun_vault() public {
        uint256 steps = vm.envOr("DEEP_STEPS_VAULT", uint256(3000));
        bytes32 seed = keccak256("neroway-vault-deep-run");
        for (uint256 i; i < steps; ++i) {
            seed = keccak256(abi.encode(seed, i));
            uint256 s = uint256(seed);
            uint256 a = s % 100;
            uint256 x = s >> 8;
            if (a < 10) v.fund(x);
            else if (a < 13) v.dust(x);
            else if (a < 14) v.minLotEdge(x);
            else if (a < 15) v.forceEth(x);
            else if (a < 16) v.poke();
            else if (a < 40) v.warp(x % 3 hours);
            else if (a < 50) v.trade(x, x & 1 == 0);
            else if (a < 54) v.donate(x % 100 ether);
            else if (a < 90) v.buyback(x, x >> 32);
            else if (a < 95) v.adminAttempts(x);
            else if (a < 96) v.ownerResetsKeeper();
            else {
                // the keeper goes quiet: the auction opens; takes at random points of a slot, some slots skipped,
                // some takes right after a trader moved the pool
                v.longSilence(x);
                uint256 rounds = 1 + (x >> 40) % 8;
                for (uint256 r; r < rounds; ++r) {
                    uint256 y = uint256(keccak256(abi.encode(x, r)));
                    if (y % 4 == 0) v.warp(1 hours + (y >> 8) % 5 hours); // let slots pass unfilled
                    if (y % 7 == 0) v.dust(y >> 48); // a dust or minimum-budget deposit while the auction is open
                    if (y % 11 == 0) v.forceEth(y >> 56); // ETH without a call: counts from the next checkpoint
                    if (y % 13 == 0) v.poke();
                    if (y % 3 == 0) v.sandwich(y >> 16);
                    else if (y % 5 == 0) v.buyback(0, 1); // a stranger tries the pool path: refused
                    else v.take(y >> 24);
                    v.warp(1 hours - (y >> 32) % 30 minutes);
                }
            }
        }
        invariant_BB_noViolation();
        invariant_BB1_ethConserved();
        invariant_BB2_nothingKept();
        invariant_BB3_budget();
        invariant_BB4_tokenFixed();
        console2.log("steps", steps);
        console2.log("keeper buys / keeper pings", v.nKeeperBuy(), v.nKeeperPing());
        console2.log("auction fills / fills after unfilled slots", v.nAuctionFill(), v.nAuctionStepped());
        console2.log("takes refused: closed / slot filled / no reference", v.nAuctionClosed(), v.nSlotFilled(), v.nNoReference());
        console2.log("stranger pool buys refused / other fails", v.nNotKeeper(), v.nOtherFail());
        console2.log("eth in / lots / funded", v.totalEthIn(), v.totalLots(), v.totalFunded());
        console2.log("burned by keeper / delivered at auction", v.totalBurned(), v.totalAuctionTokens());
        console2.log("trades / sandwiches / admin refused", v.nTrades(), v.nSandwich(), v.nAdminRefused());
        console2.log("open slots stepped / open slots with no lot (not stepped)", v.nSteppedSlots(), v.nEmptySlots());
        console2.log("dust deposits / MIN_BUDGET edges", v.nDust(), v.nEdge());
        console2.log("forced ETH / public checkpoints", v.nForced(), v.nPoke());
        console2.log("takes refused: nothing to spend", v.nNothingToSpend());
        assertGt(v.nKeeperBuy(), 50, "keeper buys");
        assertGt(v.nAuctionFill(), 10, "auction fills after silence");
        assertGt(v.nAuctionStepped(), 0, "fills after unfilled slots");
        assertGt(v.nSlotFilled() + v.nAuctionClosed(), 0, "takes refused");
        assertGt(v.nNotKeeper(), 0, "stranger refused on the pool path");
        assertGt(v.nKeeperPing(), 0, "keeper calls that only record liveness");
        assertGt(v.nSandwich(), 0, "pool moved right before a take");
        assertGt(v.nSteppedSlots(), 0, "open slots that stepped");
        assertGt(v.nDust() * v.nForced() * v.nPoke(), 0, "dust, forced ETH and checkpoints");
    }

    /// @notice A lean vault: small deposits, dust, MIN_BUDGET edges and forced ETH, epochs the keeper spends to the
    ///         last chunk, then silences with an empty or dust vault. Checks the reference against the per-slot model
    ///         through empty stretches and checkpoints.
    function test_deepRun_vault_lean() public {
        uint256 steps = vm.envOr("DEEP_STEPS_VAULT", uint256(3000));
        bytes32 seed = keccak256("neroway-vault-lean-run");
        v.fund(1 ether);
        v.drainEpoch();
        for (uint256 i; i < steps; ++i) {
            seed = keccak256(abi.encode(seed, i));
            uint256 s = uint256(seed);
            uint256 a = s % 100;
            uint256 x = s >> 8;
            if (a < 2) v.fund(x % 3 ether);
            else if (a < 9) v.dust(x);
            else if (a < 13) v.minLotEdge(x);
            else if (a < 15) v.forceEth(x % 0.2 ether);
            else if (a < 19) v.poke();
            else if (a < 21) v.drainEpoch();
            else if (a < 45) v.warp(x % 3 hours);
            else if (a < 52) v.trade(x, x & 1 == 0);
            else if (a < 54) v.donate(x % 100 ether);
            else if (a < 70) v.buyback(x, x >> 32);
            else if (a < 72) v.adminAttempts(x);
            else {
                v.longSilence(x);
                uint256 rounds = 1 + (x >> 40) % 12;
                for (uint256 r; r < rounds; ++r) {
                    uint256 y = uint256(keccak256(abi.encode(x, r)));
                    if (y % 3 == 0) v.warp(1 hours + (y >> 8) % 30 hours); // empty or unfilled stretches
                    if (y % 5 == 0) v.dust(y >> 48);
                    if (y % 7 == 0) v.minLotEdge(y >> 56);
                    if (y % 11 == 0) v.forceEth((y >> 60) % 0.5 ether);
                    if (y % 13 == 0) v.poke();
                    if (y % 4 == 0) v.sandwich(y >> 16);
                    else v.take(y >> 24);
                    v.warp(1 hours - (y >> 32) % 30 minutes);
                }
            }
        }
        invariant_BB_noViolation();
        invariant_BB1_ethConserved();
        invariant_BB2_nothingKept();
        invariant_BB3_budget();
        invariant_BB4_tokenFixed();
        console2.log("lean steps", steps);
        console2.log("keeper buys / keeper pings", v.nKeeperBuy(), v.nKeeperPing());
        console2.log("auction fills / fills after unfilled slots", v.nAuctionFill(), v.nAuctionStepped());
        console2.log("takes refused: closed / slot filled / nothing to spend", v.nAuctionClosed(), v.nSlotFilled(), v.nNothingToSpend());
        console2.log("open slots stepped / open slots with no lot (not stepped)", v.nSteppedSlots(), v.nEmptySlots());
        console2.log("dust deposits / MIN_BUDGET edges / epochs drained", v.nDust(), v.nEdge(), v.nDrains());
        console2.log("forced ETH / public checkpoints", v.nForced(), v.nPoke());
        console2.log("takes skipped: required above the taker's holdings", v.nTooDear());
        console2.log("eth in / lots / funded", v.totalEthIn(), v.totalLots(), v.totalFunded());
        assertGt(v.nEmptySlots(), 0, "open slots with no lot");
        assertGt(v.nSteppedSlots(), 0, "open slots that stepped");
        assertGt(v.nNothingToSpend(), 0, "takes refused with no lot");
        assertGt(v.nAuctionFill(), 0, "fills");
        assertGt(v.nEdge(), 0, "MIN_BUDGET edges");
        assertGt(v.nDrains(), 1, "epochs drained");
    }
}
