// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {BuybackVault} from "../../src/BuybackVault.sol";
import {ReentrantToken, FalseReturnToken} from "../mocks/Mocks.sol";
import {AdvLP} from "../adversarial/AdvUtils.sol";
import {A4Base} from "./A4_Base.sol";

/// @notice A taker contract that, while it is being paid, tries to take again, to buy as the keeper, and sends
///         part of the lot back to the vault.
contract ReenteringTaker {
    BuybackVault internal immutable v;
    bytes4 public takeErr;
    bytes4 public buybackErr;
    bool public reenteredTake;
    bool public reenteredBuyback;
    bool public sendBack;

    constructor(BuybackVault v_, IERC20 t) {
        v = v_;
        t.approve(address(v_), type(uint256).max);
    }

    function setSendBack(bool s) external {
        sendBack = s;
    }

    function go() external returns (uint256 lot, uint256 req) {
        return v.take(type(uint256).max, 0);
    }

    receive() external payable {
        if (msg.sender != address(v)) return;
        try v.take(type(uint256).max, 0) {
            reenteredTake = true;
        } catch (bytes memory r) {
            takeErr = bytes4(r);
        }
        try v.buyback(0) {
            reenteredBuyback = true;
        } catch (bytes memory r) {
            buybackErr = bytes4(r);
        }
        if (sendBack) {
            (bool ok,) = address(v).call{value: msg.value / 2}("");
            require(ok);
        }
    }
}

contract A4_AttacksThatFail is A4Base {
    using stdStorage for StdStorage;

    /// @dev Keeper fill at T0 with a 168 ETH budget, keeper silent; the auction opens at slot 72 with 1 ETH lots.
    function _openAuction() internal returns (uint256 opensAt) {
        _fund(operator, 168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        _moveSpotTo(1000e18);
        opensAt = T0 + 72 hours;
        vm.warp(opensAt);
    }

    /// @notice The payout call cannot re-enter `take` or `buyback` (even as the keeper), and ETH sent back during
    ///         the payout neither raises the lot nor counts as a second spend.
    function test_fail_reentrantTakerAndEthSentBackDuringTake() public {
        _openAuction();
        ReenteringTaker rt = new ReenteringTaker(vault, IERC20(address(proj)));
        proj.mint(address(rt), 1e30);
        vm.prank(owner);
        vault.setKeeper(address(rt)); // the taker is also the keeper, so only the guard can stop the buyback
        rt.setSendBack(true);
        uint256 v0 = address(vault).balance;
        (uint256 lot,) = rt.go();
        assertFalse(rt.reenteredTake());
        assertFalse(rt.reenteredBuyback());
        assertEq(rt.takeErr(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(rt.buybackErr(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(lot, 1 ether);
        assertEq(address(vault).balance, v0 - lot + lot / 2, "half of the lot came back");
        assertEq(vault.epochSpent(), 2 ether, "keeper chunk + one lot");
        vm.warp(block.timestamp + 1 hours);
        (,, uint256 nextLot,,) = vault.auction();
        assertEq(nextLot, 1 ether, "the sent-back ETH does not raise this epoch's cap");
    }

    /// @notice A project token that calls back into `take` from its transfer hook is stopped by the guard.
    function test_fail_reentrantTokenCannotTakeTwice() public {
        ReentrantToken rtok = new ReentrantToken();
        rtok.mint(address(this), 1e30);
        AdvLP lp = new AdvLP(pm);
        rtok.approve(address(lp), type(uint256).max);
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(rtok)), 3000, 60, IHooks(address(0)));
        pm.initialize(k, _sqrt(1000e18));
        lp.modify{value: 1e21}(k, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(3.1623e21));
        BuybackVault v = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        v.setToken(address(rtok), k);
        v.setKeeper(keeper);
        vm.stopPrank();
        vm.deal(address(v), 168 ether);
        vm.prank(keeper);
        v.buyback(0);
        vm.warp(T0 + 72 hours);
        rtok.mint(taker, 1e30);
        vm.prank(taker);
        rtok.approve(address(v), type(uint256).max);
        rtok.arm(address(v), abi.encodeCall(BuybackVault.take, (type(uint256).max, 0)));
        uint256 b0 = taker.balance;
        vm.prank(taker);
        v.take(type(uint256).max, 0);
        assertGt(rtok.reentryAttempts(), 0);
        assertFalse(rtok.lastReentrySucceeded());
        assertEq(taker.balance - b0, 1 ether, "one lot");
        assertEq(address(v).balance, 166 ether);
    }

    /// @notice A token that returns false is refused by SafeERC20 and nothing is paid.
    function test_fail_falseReturnTokenPaysNothing() public {
        FalseReturnToken ft = new FalseReturnToken();
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(ft)), 3000, 60, IHooks(address(0)));
        pm.initialize(k, _sqrt(1000e18));
        BuybackVault v = new BuybackVault(address(pm), owner);
        vm.prank(owner);
        v.setToken(address(ft), k);
        vm.deal(address(v), 168 ether);
        stdstore.target(address(v)).sig("refRate()").checked_write(uint256(1000e18));
        ft.mint(taker, 1e30);
        vm.prank(taker);
        ft.approve(address(v), type(uint256).max);
        ft.setFailing(true);
        vm.warp(T0 + 72 hours);
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(ft)));
        v.take(type(uint256).max, 0);
        assertEq(address(v).balance, 168 ether);
    }

    /// @notice Keeper and take in the same block, either order: one spend in the hour, never two.
    function test_fail_keeperAndTakeSameBlock_oneSpendPerHour() public {
        uint256 opensAt = _openAuction();
        uint256 v0 = address(vault).balance;
        vm.prank(taker);
        vault.take(type(uint256).max, 0);
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, 0, "too soon after the take");
        assertEq(v0 - address(vault).balance, 1 ether);
        // the keeper's call closed the auction; within the hour nothing else spends
        vm.warp(opensAt + 1 hours - 1);
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, opensAt + 72 hours));
        vault.take(type(uint256).max, 0);
        vm.prank(keeper);
        (e,) = vault.buyback(0);
        assertEq(e, 0);
        assertEq(v0 - address(vault).balance, 1 ether);
    }

    /// @notice Keeper first in the block: the take in the same block is refused.
    function test_fail_keeperFirstInBlock_takeRefused() public {
        uint256 opensAt = _openAuction();
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, 1 ether);
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, opensAt + 72 hours));
        vault.take(type(uint256).max, 0);
    }

    /// @notice A front-runner only changes who gets the lot; the second take in the slot reverts.
    function test_fail_frontRunTakeOnlyOneFill() public {
        _openAuction();
        vm.warp(block.timestamp + 20 minutes);
        vm.prank(attacker);
        vault.take(type(uint256).max, 0);
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.SlotFilled.selector, 72));
        vault.take(type(uint256).max, 0);
    }

    /// @notice A century without calls: the step-down loop is bounded, nothing overflows, the reference floors at 1.
    function test_fail_centuryGap_noOverflowBoundedGas() public {
        _openAuction();
        vm.warp(T0 + 36500 days);
        uint256 g = gasleft();
        (bool open,, uint256 lot, uint256 ref, uint256 req) = vault.auction();
        uint256 used = g - gasleft();
        assertTrue(open);
        assertEq(ref, 1);
        assertEq(lot, uint256(167 ether) / 168);
        assertGt(req, 0);
        assertLt(used, 60_000, "bounded");
    }

    /// @notice The largest reference a keeper fill can set (bought up to 2^127 for 1 wei) times every ETH in
    ///         existence does not overflow `lot x ref x m`.
    function test_fail_extremeRefTimesHugeLot_noOverflow() public {
        _openAuction();
        uint256 maxRef = Math.mulDiv(uint256(type(uint128).max), 1e18, 1);
        stdstore.target(address(vault)).sig("refRate()").checked_write(maxRef);
        vm.deal(address(vault), 120_000_000 ether);
        vm.warp(T0 + 7 days); // fresh epoch, budget = whole balance
        (bool open,, uint256 lot,, uint256 req) = vault.auction();
        assertTrue(open);
        assertGt(lot, 700_000 ether);
        assertGt(req, 0);
    }

    /// @notice Nothing but keeper silence opens the auction: setKeeper, donations and a take leave `opensAt`
    ///         where it is, and a new keeper's first call closes it.
    function test_fail_cannotReopenEarlyOrCloseWithoutTheKeeper() public {
        _fund(operator, 168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        vm.warp(T0 + 72 hours - 1);
        _fund(attacker, 1 ether);
        vm.prank(owner);
        vault.setKeeper(makeAddr("k2"));
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 72 hours));
        vault.take(type(uint256).max, 0);
        vm.warp(T0 + 72 hours);
        vm.prank(owner);
        vault.setKeeper(keeper);
        (bool open,,,,) = vault.auction();
        assertTrue(open, "setKeeper does not close it");
        vm.prank(taker);
        vault.take(type(uint256).max, 0);
        vm.warp(T0 + 73 hours);
        (open,,,,) = vault.auction();
        assertTrue(open, "a take does not close it");
        vm.prank(keeper);
        vault.buyback(0);
        (open,,,,) = vault.auction();
        assertFalse(open, "only a keeper call closes it");
    }

    /// @notice Model check of the reference over 40 slots with lots always present: fills at random points of
    ///         random slots and random gaps. After a fill the reference is the paid rate held between 0.99 x ref
    ///         (rounded up) and 2 x ref, and it falls
    ///         exactly one step per unfilled open slot: no double count, no skipped step, no underflow.
    function testFuzz_fail_refFollowsTheModel(uint256 seed) public {
        uint256 opensAt = _openAuction();
        proj.mint(taker, 1e60); // random fill points can lift the reference far above the market
        uint256 model = vault.refRate();
        uint256 lastFillSlot = 71; // the open slot 72 is the first that can step
        for (uint256 s = 72; s < 112; ++s) {
            seed = uint256(keccak256(abi.encode(seed)));
            bool fill = seed % 3 != 0;
            uint256 at = (seed >> 8) % 1 hours;
            vm.warp(opensAt + (s - 72) * 1 hours + at);
            (,,, uint256 ref,) = vault.auction();
            uint256 steps = s - lastFillSlot - 1;
            uint256 expect = model;
            for (uint256 i; i < steps; ++i) {
                expect = expect * 99 / 100;
            }
            assertApproxEqRel(ref, expect, 1e12, "ref = model x 0.99^unfilled");
            assertLe(ref, model, "never above the stored reference");
            if (fill) {
                vm.prank(taker);
                (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
                uint256 paid = req * 1e18 / lot;
                uint256 fl = (ref * 99 + 99) / 100;
                uint256 want = paid > ref * 2 ? ref * 2 : paid < fl ? fl : paid;
                assertEq(vault.refRate(), want == 0 ? 1 : want);
                assertLe(vault.refRate(), ref * 2, "at most 2x per fill (R4-03, R4-05)");
                model = vault.refRate();
                lastFillSlot = s;
            }
        }
    }

    /// @notice Budget accounting across epoch rollovers with random deposits and takes: per epoch the ETH spent never
    ///         exceeds the snapshot, and no lot exceeds budget / 168.
    function testFuzz_fail_budgetAcrossRollovers(uint256 seed) public {
        _openAuction();
        uint256 t = block.timestamp;
        uint256 curEpoch = type(uint256).max;
        uint256 spentInEpoch;
        for (uint256 i; i < 120; ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            t += (seed % 5) * 1 hours + (seed >> 16) % 1 hours;
            vm.warp(t);
            if ((seed >> 32) % 4 == 0) _fund(operator, ((seed >> 40) % 300) * 1 ether + (seed >> 80) % 1000);
            uint256 ep = (t - vault.epochOrigin()) / 7 days;
            if (ep != curEpoch) {
                curEpoch = ep;
                spentInEpoch = 0;
            }
            (bool f, uint256 lot,,) = _takeAtMarket(taker, 100);
            if (!f) continue;
            t = block.timestamp; // same slot, so same epoch
            spentInEpoch += lot;
            assertEq(vault.epochSpent(), spentInEpoch + (ep == 0 ? 1 ether : 0), "spent tracks lots");
            assertLe(vault.epochSpent(), vault.epochBudget(), "BB-3 epoch");
            assertLe(lot, vault.epochBudget() / 168, "BB-3 per call");
        }
    }
}
