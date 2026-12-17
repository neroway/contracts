// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {toBalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BuybackVault} from "../src/BuybackVault.sol";
import {MockERC20, FeeOnTransferToken} from "./mocks/Mocks.sol";
import {V4Helper} from "./utils/V4Helper.sol";

abstract contract VaultBase is Test {
    uint256 constant T0 = 1_800_000_000;
    IPoolManager pm;
    V4Helper helper;
    MockERC20 proj;
    BuybackVault vault;
    PoolKey key;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address dead = 0x000000000000000000000000000000000000dEaD;

    function setUp() public virtual {
        vm.warp(T0);
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        helper = new V4Helper(pm);
        proj = new MockERC20("Project", "PROJ", 18);
        proj.mint(address(this), 1e30);
        proj.approve(address(helper), type(uint256).max);
        vm.deal(address(this), 1e24);
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, helper.sqrtPriceX96(1000, 1)); // 1 ETH = 1000 PROJ
        helper.addFullRange{value: 1e23}(key, 1e22);
        vault = new BuybackVault(address(pm), owner);
    }

    function _ready(uint256 ethIn) internal {
        vm.prank(owner);
        vault.setToken(address(proj), key);
        vm.prank(owner);
        vault.setKeeper(keeper);
        vm.deal(address(vault), ethIn);
    }

    receive() external payable {}
}

/// @notice An auction taker that cannot receive ETH.
contract RejectingTaker {
    function go(BuybackVault v, IERC20 t) external {
        t.approve(address(v), type(uint256).max);
        v.take(type(uint256).max, 0);
    }
}

contract BuybackVaultTest is VaultBase {
    using stdStorage for StdStorage;
    using PoolIdLibrary for PoolKey;
    // ================================================================== owner setup

    function test_setToken_once() public {
        vm.prank(owner);
        vault.setToken(address(proj), key);
        assertEq(vault.token(), address(proj));
        assertEq(Currency.unwrap(vault.poolKey().currency1), address(proj));
        vm.prank(owner);
        vm.expectRevert(BuybackVault.TokenAlreadySet.selector);
        vault.setToken(address(proj), key);
    }

    function test_setToken_revert_NotOwner() public {
        vm.prank(keeper);
        vm.expectRevert(BuybackVault.NotOwner.selector);
        vault.setToken(address(proj), key);
    }

    function test_setToken_revert_BadPool() public {
        vm.startPrank(owner);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(0), key);
        PoolKey memory k = key;
        k.currency0 = Currency.wrap(address(1));
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), k);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(makeAddr("other"), key);
        PoolKey memory uninit = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 500, 10, IHooks(address(0)));
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), uninit);
        vm.stopPrank();
    }

    function test_setKeeper() public {
        vm.prank(keeper);
        vm.expectRevert(BuybackVault.NotOwner.selector);
        vault.setKeeper(keeper);
        vm.expectEmit(address(vault));
        emit BuybackVault.KeeperSet(keeper);
        vm.prank(owner);
        vault.setKeeper(keeper);
        assertEq(vault.keeper(), keeper);
    }

    // ================================================================== buyback

    function test_buyback_revert_TokenNotSet_ethAccumulates() public {
        vm.deal(address(this), 10 ether);
        (bool ok,) = address(vault).call{value: 5 ether}("");
        assertTrue(ok);
        vm.prank(owner);
        vault.setKeeper(keeper);
        vm.prank(keeper);
        vm.expectRevert(BuybackVault.TokenNotSet.selector);
        vault.buyback(0);
        assertEq(address(vault).balance, 5 ether);
        assertEq(vault.nextSpend(), 0);
    }

    function test_buyback_burnsEverythingBought() public {
        _ready(168 ether);
        uint256 deadBefore = proj.balanceOf(dead);
        vm.prank(keeper);
        (uint256 ethIn, uint256 burned) = vault.buyback(0);
        assertEq(ethIn, 1 ether, "budget / 168");
        assertEq(address(vault).balance, 167 ether, "BB-1");
        assertEq(proj.balanceOf(address(vault)), 0, "BB-2 vault empty");
        assertEq(proj.balanceOf(dead) - deadBefore, burned, "BB-2 dead got all");
        assertGt(burned, 990 ether);
        assertEq(vault.epochBudget(), 168 ether);
        assertEq(vault.epochSpent(), 1 ether);
    }

    function test_buyback_emitsBurned() public {
        _ready(168 ether);
        vm.recordLogs();
        vm.prank(keeper);
        (uint256 ethIn, uint256 burned) = vault.buyback(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == BuybackVault.Burned.selector) {
                (uint256 a, uint256 bought, uint256 b) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                assertEq(a, ethIn);
                assertEq(b, burned);
                assertEq(bought, burned, "no donation: everything burned was bought");
                seen = true;
            }
        }
        assertTrue(seen);
    }

    function test_buyback_donatedTokensAreBurnedToo() public {
        _ready(168 ether);
        proj.mint(address(vault), 5 ether);
        uint256 deadBefore = proj.balanceOf(dead);
        vm.prank(keeper);
        (, uint256 burned) = vault.buyback(0);
        assertEq(proj.balanceOf(address(vault)), 0);
        assertEq(proj.balanceOf(dead) - deadBefore, burned);
        assertGt(burned, 5 ether);
    }

    function test_buyback_keeperTooSoon_returnsAndRecordsLiveness() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        uint256 bal = address(vault).balance;
        vm.warp(T0 + 1 hours - 1);
        vm.prank(keeper);
        (uint256 e, uint256 b) = vault.buyback(0);
        assertEq(e, 0);
        assertEq(b, 0);
        assertEq(address(vault).balance, bal, "nothing spent");
        assertEq(vault.lastKeeperActivity(), T0 + 1 hours - 1, "liveness recorded");
        vm.warp(T0 + 1 hours);
        vm.prank(keeper);
        (e,) = vault.buyback(0);
        assertEq(e, 1 ether);
    }

    function test_buyback_revert_NotKeeper_always() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(BuybackVault.NotKeeper.selector);
        vault.buyback(0);
        // after 72 h of silence the public path is the auction, never the pool swap
        vm.warp(T0 + 72 hours);
        vm.prank(stranger);
        vm.expectRevert(BuybackVault.NotKeeper.selector);
        vault.buyback(0);
        // a removed keeper cannot call either
        vm.prank(owner);
        vault.setKeeper(address(0));
        vm.prank(address(0));
        vm.expectRevert(BuybackVault.NotKeeper.selector);
        vault.buyback(0);
    }

    function test_take_opensAfterSilence_closesWhenKeeperReturns() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        proj.approve(address(vault), type(uint256).max);
        vm.warp(T0 + 72 hours - 1);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 72 hours));
        vault.take(type(uint256).max, 0);
        vm.warp(T0 + 72 hours);
        (uint256 lot,) = vault.take(type(uint256).max, 0);
        assertEq(lot, 1 ether);
        // the keeper returns: liveness recorded, nothing spent within the hour, the auction closes for 72 h
        vm.warp(T0 + 72 hours + 30 minutes);
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, 0, "an auction fill counts toward the hourly cadence");
        vm.warp(T0 + 73 hours + 30 minutes);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 144 hours + 30 minutes));
        vault.take(type(uint256).max, 0);
    }

    function test_take_oneFillPerSlot() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        proj.approve(address(vault), type(uint256).max);
        vm.warp(T0 + 72 hours + 59 minutes);
        vault.take(type(uint256).max, 0);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.SlotFilled.selector, 72));
        vault.take(type(uint256).max, 0);
        // the next slot opens at its own start, whatever time the last fill took place
        vm.warp(T0 + 73 hours);
        (uint256 lot,) = vault.take(type(uint256).max, 0);
        assertEq(lot, 1 ether);
    }

    function test_buyback_keeperLiveness_survivesEmptyVault() public {
        _ready(0);
        // the vault stays empty for four days; the keeper keeps calling and is recorded alive each time
        for (uint256 h = 1; h <= 96; ++h) {
            vm.warp(T0 + h * 1 hours);
            vm.prank(keeper);
            (uint256 e,) = vault.buyback(0);
            assertEq(e, 0);
        }
        assertEq(vault.lastKeeperActivity(), T0 + 96 hours);
        vm.deal(address(vault), 168 ether);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 168 hours));
        vault.take(type(uint256).max, 0);
    }

    function test_take_revert_NoReferencePrice_withoutKeeperFill() public {
        vm.prank(owner);
        vault.setToken(address(proj), key);
        vm.deal(address(vault), 168 ether);
        vm.warp(T0 + 72 hours);
        vm.expectRevert(BuybackVault.NoReferencePrice.selector);
        vault.take(type(uint256).max, 0);
        (bool open,,,,) = vault.auction();
        assertFalse(open);
    }

    function test_refRate_isTheKeeperFillRate() public {
        _ready(168 ether);
        vm.prank(keeper);
        (uint256 ethIn, uint256 burned) = vault.buyback(0);
        assertEq(vault.refRate(), burned * 1e18 / ethIn, "bought per ETH spent, no donation here");
        assertEq(vault.refSlot(), 1, "steps count from the slot after the fill");
        assertApproxEqRel(vault.refRate(), 1000e18, 0.02e18, "about 1000 PROJ per ETH");
    }

    function test_take_priceFallsFromStartToEndOverTheSlot() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        uint256 ref = vault.refRate();
        uint256[3] memory at = [uint256(0), 30 minutes, 1 hours - 1];
        uint256[3] memory mBps = [uint256(20_000), 12_500, uint256(5_005)];
        for (uint256 i; i < 3; ++i) {
            vm.warp(T0 + 72 hours + at[i]);
            (bool open, uint256 slot, uint256 lot, uint256 r, uint256 req) = vault.auction();
            assertTrue(open);
            assertEq(slot, 72);
            assertEq(lot, 1 ether);
            assertEq(r, ref, "no unfilled slot yet");
            assertEq(req, Math.mulDiv(Math.mulDiv(lot, ref, 1e18, Math.Rounding.Ceil), mBps[i], 10_000, Math.Rounding.Ceil));
        }
    }

    function test_take_paysLotAndBurnsRequired_noPoolCall() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        vm.prank(owner);
        vault.setKeeper(address(0));
        address taker = makeAddr("taker");
        proj.transfer(taker, 1e24);
        vm.prank(taker);
        proj.approve(address(vault), type(uint256).max);
        vm.warp(T0 + 72 hours + 45 minutes);
        (,,, uint256 ref, uint256 req) = vault.auction();
        uint256 deadBefore = proj.balanceOf(dead);
        uint256 vaultBefore = address(vault).balance;
        vm.expectCall(address(pm), "", 0); // P4: the auction never touches the pool
        vm.expectEmit(address(vault));
        emit BuybackVault.AuctionFilled(72, taker, 1 ether, req, (ref * 99 + 99) / 100); // one step, rounded up
        vm.prank(taker);
        (uint256 lot, uint256 required) = vault.take(req, 0);
        assertEq(lot, 1 ether);
        assertEq(required, req);
        assertEq(taker.balance, 1 ether, "lot paid to the taker");
        assertEq(address(vault).balance, vaultBefore - 1 ether, "BB-1");
        assertEq(proj.balanceOf(dead) - deadBefore, req, "tokens straight to the dead address");
        assertEq(proj.balanceOf(address(vault)), 0, "BB-2");
        assertEq(vault.epochSpent(), 2 ether, "BB-3 counts the lot");
        assertEq(vault.lastAuctionSlot(), 73);
    }

    function test_take_revert_AboveMaximum() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        proj.approve(address(vault), type(uint256).max);
        vm.warp(T0 + 72 hours);
        (,,,, uint256 req) = vault.auction();
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AboveMaximum.selector, req, req - 1));
        vault.take(req - 1, 0);
    }

    function test_take_refFallsAtMostOneStepPerFill_andFollowsAFillAbove() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        uint256 ref = vault.refRate();
        proj.approve(address(vault), type(uint256).max);
        // a fill at the last second of the slot pays about half the reference: the reference falls one step only
        vm.warp(T0 + 73 hours - 1);
        vault.take(type(uint256).max, 0);
        assertEq(vault.refRate(), (ref * 99 + 99) / 100, "down by REF_STEP_BPS, rounded up");
        // a fill at the start of the next slot pays twice the reference: the reference follows it
        ref = vault.refRate();
        vm.warp(T0 + 73 hours);
        (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
        assertEq(vault.refRate(), req * 1e18 / lot);
        assertApproxEqRel(vault.refRate(), 2 * ref, 1e12);
    }

    function test_auction_unfilledSlotsStepTheReferenceDown() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        uint256 ref = vault.refRate();
        // slot 72 is the first open slot; each slot after it that ended unfilled lowers the reference one step
        uint256 expect = ref;
        for (uint256 k; k < 10; ++k) {
            vm.warp(T0 + (72 + k) * 1 hours);
            (,,, uint256 r,) = vault.auction();
            assertApproxEqRel(r, expect, 1e9, "ref * 0.99^k");
            expect = expect * 99 / 100;
        }
        // a 2.5x rally in the token is below the end price at first and reached after enough unfilled slots
        uint256 market = ref * 10 / 25;
        uint256 waited;
        for (uint256 k; k < 200; ++k) {
            vm.warp(T0 + (72 + k) * 1 hours + 1 hours - 1);
            (,, uint256 lot,, uint256 req) = vault.auction();
            if (req * 1e18 / lot <= market) {
                waited = k;
                break;
            }
        }
        assertGt(waited, 0, "closed at first");
        assertLt(waited, 30, "open again within 30 hours");
    }

    function test_auction_stepDownNeverReachesZero() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        vm.warp(T0 + 72 hours + 6000 hours);
        (bool open,,, uint256 r, uint256 req) = vault.auction();
        assertEq(r, 1, "floored at one");
        assertTrue(open);
        assertGt(req, 0);
    }

    function test_take_revert_NothingToSpend() public {
        _ready(0);
        vm.prank(keeper);
        vault.buyback(0); // empty: liveness only, no reference
        stdstore.target(address(vault)).sig("refRate()").checked_write(uint256(1000e18));
        vm.warp(T0 + 72 hours);
        vm.expectRevert(BuybackVault.NothingToSpend.selector);
        vault.take(type(uint256).max, 0);
    }

    function test_take_revert_ShortDelivery() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        BuybackVault v = new BuybackVault(address(pm), owner);
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(fot)), 3000, 60, IHooks(address(0)));
        pm.initialize(k, helper.sqrtPriceX96(1000, 1));
        vm.prank(owner);
        v.setToken(address(fot), k);
        vm.deal(address(v), 168 ether);
        stdstore.target(address(v)).sig("refRate()").checked_write(uint256(1000e18));
        fot.mint(address(this), 1e24);
        fot.approve(address(v), type(uint256).max);
        vm.warp(T0 + 72 hours);
        (,,,, uint256 req) = v.auction();
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.ShortDelivery.selector, req - req / 100, req));
        v.take(type(uint256).max, 0);
    }

    function test_take_revert_PayoutFailed() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        RejectingTaker t = new RejectingTaker();
        proj.transfer(address(t), 1e24);
        vm.warp(T0 + 72 hours);
        vm.expectRevert(BuybackVault.PayoutFailed.selector);
        t.go(vault, IERC20(address(proj)));
    }

    function test_buyback_keeperNothingToSpend_returns() public {
        _ready(0);
        vm.warp(T0 + 5 hours);
        vm.prank(keeper);
        (uint256 e, uint256 b) = vault.buyback(0);
        assertEq(e + b, 0);
        assertEq(vault.lastKeeperActivity(), T0 + 5 hours);
        assertEq(vault.epochTag(), 0, "no snapshot written by a call that spends nothing");
        vm.deal(address(vault), 100); // budget / 168 rounds to zero
        vm.prank(keeper);
        (e, b) = vault.buyback(0);
        assertEq(e + b, 0);
    }

    function test_buyback_emptyVaultEarlyInEpoch_doesNotZeroTheBudget() public {
        _ready(0);
        vm.prank(keeper);
        vault.buyback(0); // empty: returns without writing a zero budget for the epoch
        vm.deal(address(vault), 168 ether);
        vm.warp(T0 + 1 hours);
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, 1 ether);
        assertEq(vault.epochBudget(), 168 ether);
    }
    function test_buyback_revert_BelowMinimum() public {
        _ready(168 ether);
        vm.prank(keeper);
        vm.expectPartialRevert(BuybackVault.BelowMinimum.selector);
        vault.buyback(10_000 ether);
        assertEq(address(vault).balance, 168 ether);
    }

    function test_unlockCallback_revert_NotManager() public {
        vm.expectRevert(BuybackVault.NotManager.selector);
        vault.unlockCallback(abi.encode(uint256(1)));
    }

    function test_epochBudget_neverExceeded_andResets() public {
        _ready(168 ether);
        uint256 spent;
        // 168 hourly calls spend exactly the budget; the next call in the same epoch finds nothing left
        for (uint256 i; i < 168; ++i) {
            vm.warp(T0 + i * 1 hours);
            vm.prank(keeper);
            (uint256 e,) = vault.buyback(0);
            assertLe(e, 1 ether, "BB-3 per call");
            spent += e;
        }
        assertEq(spent, 168 ether);
        assertEq(vault.epochSpent(), 168 ether);
        assertEq(address(vault).balance, 0);
        // 168 hourly slots fill the epoch; a top-up waits for the next epoch's snapshot
        vm.deal(address(vault), 84 ether);
        vm.warp(T0 + 7 days - 1);
        vm.prank(keeper);
        (uint256 e1,) = vault.buyback(0);
        assertEq(e1, 0, "too soon: the keeper call returns without spending");
        assertEq(vault.nextSpend(), 0, "nothing left in this epoch");
        vm.warp(T0 + 7 days);
        vm.prank(keeper);
        (uint256 e2,) = vault.buyback(0);
        assertEq(e2, 0.5 ether, "new epoch budget 84 / 168");
        assertEq(vault.epochBudget(), 84 ether);
    }
    function test_epochBudget_midEpochTopUpDoesNotRaiseCap() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        vm.deal(address(vault), address(vault).balance + 1000 ether);
        vm.warp(T0 + 1 hours);
        vm.prank(keeper);
        (uint256 e,) = vault.buyback(0);
        assertEq(e, 1 ether, "cap stays budget / 168");
    }

    /// @dev A manager that reports more ETH owed than the vault offered is refused before anything is settled.
    function test_unlockCallback_revert_Overspend() public {
        _ready(168 ether);
        uint256 spend = 1 ether; // budget / 168
        vm.mockCall(
            address(pm),
            abi.encodeWithSelector(IPoolManager.swap.selector),
            abi.encode(toBalanceDelta(-int128(int256(spend + 1)), int128(1000e18)))
        );
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.Overspend.selector, spend + 1, spend));
        vault.buyback(0);
        assertEq(address(vault).balance, 168 ether);
    }

    function test_setToken_revert_BadPool_hookOrHighFee() public {
        PoolKey memory k = key;
        k.fee = 10_001;
        vm.prank(owner);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), k);
        k = key;
        k.hooks = IHooks(address(0x1234));
        vm.prank(owner);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), k);
        k = key;
        k.fee = 0x800000; // dynamic fee flag
        vm.prank(owner);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), k);
    }

    function test_setToken_revert_BadPool_initialisedHookedOrHighFeePool() public {
        // a hook with only BEFORE_DONATE set (1 << 5): initialize calls nothing, so the pool exists
        PoolKey memory k = key;
        k.hooks = IHooks(address(uint160(1 << 100) | uint160(1 << 5)));
        pm.initialize(k, helper.sqrtPriceX96(1000, 1));
        vm.prank(owner);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), k);
        k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 10_001, 200, IHooks(address(0)));
        pm.initialize(k, helper.sqrtPriceX96(1000, 1));
        vm.prank(owner);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), k);
    }

    function test_setToken_acceptsOnePercentPool() public {
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 10_000, 200, IHooks(address(0)));
        pm.initialize(k, helper.sqrtPriceX96(1000, 1));
        vm.prank(owner);
        vault.setToken(address(proj), k);
        assertEq(vault.poolKey().fee, 10_000);
    }

    function test_buyback_revert_EmptyFill() public {
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 500, 10, IHooks(address(0)));
        pm.initialize(k, helper.sqrtPriceX96(1000, 1)); // initialized, no liquidity
        vm.prank(owner);
        vault.setToken(address(proj), k);
        vm.prank(owner);
        vault.setKeeper(keeper);
        vm.deal(address(vault), 168 ether);
        vm.prank(keeper);
        vm.expectRevert(BuybackVault.EmptyFill.selector);
        vault.buyback(0);
    }

    function test_buyback_revert_EmptyFill_noTokensOut() public {
        // a pool so far off that a whole chunk buys less than one raw token
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 500, 10, IHooks(address(0)));
        pm.initialize(k, uint160((uint256(1) << 96) / 1e12)); // 1e-24 PROJ per ETH
        helper.addFullRange{value: 1e20}(k, 1e7);
        vm.prank(owner);
        vault.setToken(address(proj), k);
        vm.prank(owner);
        vault.setKeeper(keeper);
        vm.deal(address(vault), 168 ether);
        vm.prank(keeper);
        vm.expectRevert(BuybackVault.EmptyFill.selector);
        vault.buyback(0);
    }

    function test_buyback_burnedEventSeparatesBoughtFromDonation() public {
        _ready(168 ether);
        proj.mint(address(vault), 5e18); // a donation
        vm.prank(keeper);
        vm.recordLogs();
        (, uint256 burned) = vault.buyback(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("Burned(uint256,uint256,uint256)");
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == sig) {
                (uint256 ethIn, uint256 bought, uint256 b) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                assertEq(ethIn, 1 ether);
                assertEq(b, burned);
                assertEq(b - bought, 5e18, "donation reported apart from the buy");
                seen = true;
            }
        }
        assertTrue(seen);
    }

    // ------------------------------------------------------------------ MIN_LOT and checkpoints

    function test_minLot_noBudgetBelowMinimum() public {
        _ready(vault.MIN_BUDGET() - 1);
        assertEq(vault.nextSpend(), 0, "MIN_BUDGET - 1 is no budget");
        vm.deal(address(vault), vault.MIN_BUDGET());
        assertEq(vault.nextSpend(), vault.MIN_LOT());
    }

    function test_buyback_dustChunk_returnsZeroAndRecordsLiveness() public {
        _ready(1000);
        vm.warp(T0 + 5 hours);
        vm.expectCall(address(pm), "", 0);
        vm.prank(keeper);
        (uint256 ethIn, uint256 burned) = vault.buyback(0);
        assertEq(ethIn, 0);
        assertEq(burned, 0);
        assertEq(vault.lastKeeperActivity(), T0 + 5 hours, "liveness recorded");
        assertEq(vault.lastBuyback(), 0, "no buyback recorded");
        assertEq(vault.epochTag(), 0, "no snapshot written");
    }

    /// @dev Empty vault, keeper alive once at T0, reference 1000 PROJ per ETH: the auction opens at slot 72.
    function _emptyWithReference() internal returns (uint256 ref) {
        _ready(0);
        vm.prank(keeper);
        vault.buyback(0);
        ref = 1000e18;
        stdstore.target(address(vault)).sig("refRate()").checked_write(ref);
    }

    function test_auction_slotsWithNoLot_neverStep() public {
        uint256 ref = _emptyWithReference();
        vm.warp(T0 + 300 hours);
        (bool open,, uint256 lot, uint256 r,) = vault.auction();
        assertFalse(open);
        assertEq(lot, 0);
        assertEq(r, ref, "228 open slots with no lot");
    }

    /// @notice ETH that arrives without a call (a forced transfer, a deposit the chain credits) shows as a lot at
    ///         once but makes no slot count until the next checkpoint, past or future.
    function test_checkpoint_forcedEthCountsOnlyFromTheNextCheckpoint() public {
        uint256 ref = _emptyWithReference();
        vm.warp(T0 + 100 hours);
        vm.deal(address(vault), 168 ether);
        (bool open,, uint256 lot, uint256 r,) = vault.auction();
        assertTrue(open);
        assertEq(lot, 1 ether);
        assertEq(r, ref, "the 28 slots before it had no lot");
        vm.warp(T0 + 110 hours);
        (,,, r,) = vault.auction();
        assertEq(r, ref, "no checkpoint yet: no slot counts");
        vm.prank(makeAddr("anyone"));
        vault.checkpoint();
        assertEq(vault.refRate(), ref);
        assertEq(vault.refSlot(), 110);
        assertEq(vault.checkpointBalance(), 168 ether);
        vm.warp(T0 + 115 hours);
        (,,, r,) = vault.auction();
        assertApproxEqRel(r, Math.mulDiv(ref, 99 ** 5, 100 ** 5), 1e9, "five slots with a lot since the checkpoint");
    }

    /// @notice A deposit through `receive` applies the steps owed so far before it records the new balance: the
    ///         auction's reference is the same just before and just after, and equals the stored one.
    function test_receive_appliesPendingStepsBeforeRecordingTheBalance() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        uint256 r0 = vault.refRate();
        vm.warp(T0 + 80 hours + 10 minutes); // slots 72 to 79 ended unfilled with lots
        (,,, uint256 before,) = vault.auction();
        assertApproxEqRel(before, Math.mulDiv(r0, 99 ** 8, 100 ** 8), 1e9);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
        (,,, uint256 afterR,) = vault.auction();
        assertEq(afterR, before, "the deposit does not move this slot's reference");
        assertEq(vault.refRate(), before, "auction() and the stored state agree");
        assertEq(vault.refSlot(), 80);
        assertEq(vault.checkpointBalance(), 168 ether);
    }

    function test_receive_beforeToken_recordsNothing_setTokenRecordsTheBalance() public {
        (bool ok,) = address(vault).call{value: 5 ether}("");
        assertTrue(ok);
        assertEq(vault.checkpointBalance(), 0);
        vm.prank(owner);
        vault.setToken(address(proj), key);
        assertEq(vault.checkpointBalance(), 5 ether);
    }

    /// @notice `receive` writes storage once the token is set, so a 2300 gas stipend send is refused; the treasury
    ///         funds the vault with a plain call.
    function test_receive_stipendSendRefusedOnceTokenIsSet() public {
        _ready(0);
        vm.expectRevert();
        payable(address(vault)).transfer(1 ether);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
    }

    /// @notice An exhausted recorded epoch offers no lot, so its slots never step, even with ETH in the vault;
    ///         the next epoch's slots do.
    function test_auction_exhaustedEpochNeverSteps_nextEpochDoes() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        uint256 r0 = vault.refRate();
        stdstore.target(address(vault)).sig("epochSpent()").checked_write(uint256(168 ether));
        vm.warp(T0 + 150 hours);
        (bool open,, uint256 lot, uint256 r,) = vault.auction();
        assertFalse(open);
        assertEq(lot, 0);
        assertEq(r, r0, "slots 72 to 149 had no lot");
        vm.warp(T0 + 178 hours);
        (open,, lot, r,) = vault.auction();
        assertTrue(open);
        assertEq(lot, uint256(167 ether) / 168);
        assertApproxEqRel(r, Math.mulDiv(r0, 99 ** 10, 100 ** 10), 1e9, "slots 168 to 177 only");
    }

    function test_take_revert_LotBelowMinimum() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        proj.approve(address(vault), type(uint256).max);
        vm.warp(T0 + 72 hours);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.LotBelowMinimum.selector, 1 ether, 1 ether + 1));
        vault.take(type(uint256).max, 1 ether + 1);
        (uint256 lot,) = vault.take(type(uint256).max, 1 ether);
        assertEq(lot, 1 ether);
    }

    /// @notice In reachable states a lot is 0 or at least `MIN_LOT`: a fresh budget is at least `MIN_BUDGET` and an
    ///         epoch has one spend per slot, so `budget - spent` never falls under a chunk before the epoch ends. The
    ///         guards still hold when that state is forced: a remainder under `MIN_LOT` is nothing to spend for the
    ///         keeper (no swap, liveness kept) and for the auction (closed, `take` refused).
    function test_epochRemainderBelowMinLot_isNothingToSpend() public {
        _ready(168 ether);
        vm.prank(keeper);
        vault.buyback(0);
        stdstore.target(address(vault)).sig("epochSpent()").checked_write(uint256(168 ether) - 100);
        assertEq(vault.nextSpend(), 0, "a 100 wei remainder is nothing to spend");

        vm.warp(T0 + 1 hours);
        vm.expectCall(address(pm), "", 0);
        vm.prank(keeper);
        (uint256 ethIn, uint256 burned) = vault.buyback(0);
        assertEq(ethIn, 0);
        assertEq(burned, 0);
        assertEq(vault.lastKeeperActivity(), T0 + 1 hours, "liveness recorded");
        assertEq(vault.epochSpent(), uint256(168 ether) - 100, "nothing spent");

        vm.warp(T0 + 73 hours + 30 minutes);
        (bool open,, uint256 lot,,) = vault.auction();
        assertFalse(open);
        assertEq(lot, 0);
        proj.approve(address(vault), type(uint256).max);
        vm.expectRevert(BuybackVault.NothingToSpend.selector);
        vault.take(type(uint256).max, 0);
    }

    function test_checkpoint_revert_TokenNotSet() public {
        vm.expectRevert(BuybackVault.TokenNotSet.selector);
        vault.checkpoint();
    }
}
