// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";

import {BuybackVault} from "../../src/BuybackVault.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {V4Helper} from "../utils/V4Helper.sol";

/// @notice Drives the BuybackVault against the real v4 PoolManager: funding, time, keeper buybacks, refused stranger
///         buybacks, auction takes at any point of a slot, skipped slots, price moves from other traders around a
///         take, donations, and refused admin calls. Flags one violation per BB id.
contract VaultHandler is Test {
    using PoolIdLibrary for PoolKey;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IPoolManager public pm;
    V4Helper public helper;
    MockERC20 public proj;
    BuybackVault public vault;
    PoolKey internal key;
    address public owner;
    address public keeper;
    address public stranger;
    address public trader;

    uint256 public clock;
    uint256 public lastVaultEth;
    uint256 public lastSuccess;
    bytes32 public firstPoolId;

    // ghosts
    uint256 public totalEthIn;
    uint256 public totalLots;
    uint256 public totalAuctionTokens;
    uint256 public totalBurned;
    uint256 public totalBought;
    uint256 public totalDonated;
    uint256 public totalFunded;
    mapping(uint256 => uint256) public spentInEpoch;

    // counters
    uint256 public nKeeperBuy;
    uint256 public nAuctionFill;
    uint256 public nAuctionStepped;
    uint256 public nAuctionClosed;
    uint256 public nSlotFilled;
    uint256 public lastTakeSlot = type(uint256).max;
    uint256 public nNotKeeper;
    uint256 public nOtherFail;
    uint256 public nAdminRefused;
    uint256 public nTrades;
    uint256 public nKeeperPing;
    uint256 public nSandwich;
    uint256 public nNoReference;
    uint256 public nDust;
    uint256 public nDrains;
    uint256 public nTooDear;
    uint256 public nForced;
    uint256 public nPoke;
    uint256 public nEdge;
    uint256 public nNothingToSpend;
    uint256 public nEmptySlots; // open slots that offered no lot of at least MIN_LOT, so never stepped
    uint256 public nSteppedSlots;

    // model of the reference, written from the rules and not from the vault's code: a per-slot walk
    uint256 public mRef;
    uint256 public mSlot;
    uint256 public mBal;

    // violations
    bool public vBB1;
    bool public vBB2;
    bool public vBB3;
    bool public vBB4;
    bool public vBB5;
    bool public vBB6;
    bool public vBB7;
    string public lastViolation;

    constructor() {
        clock = 1_800_000_000;
        vm.warp(clock);
        owner = makeAddr("vaultOwner");
        keeper = makeAddr("keeper");
        stranger = makeAddr("stranger");
        trader = makeAddr("trader");
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        helper = new V4Helper(pm);
        proj = new MockERC20("Project", "PROJ", 18);
        proj.mint(address(this), 1e30);
        proj.approve(address(helper), type(uint256).max);
        vm.deal(address(this), 1e24);
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, helper.sqrtPriceX96(1000, 1));
        helper.addFullRange{value: 1e23}(key, 1e22);
        vault = new BuybackVault(address(pm), owner);
        vm.prank(owner);
        vault.setToken(address(proj), key);
        vm.prank(owner);
        vault.setKeeper(keeper);
        proj.mint(trader, 1e27);
        vm.prank(trader);
        proj.approve(address(helper), type(uint256).max);
        vm.deal(trader, 1e24);
        proj.mint(stranger, 1e30);
        vm.prank(stranger);
        proj.approve(address(vault), type(uint256).max);
        firstPoolId = keccak256(abi.encode(vault.poolKey()));
    }

    function anyViolation() external view returns (bool) {
        return vBB1 || vBB2 || vBB3 || vBB4 || vBB5 || vBB6 || vBB7;
    }

    function poolUnchanged() external view returns (bool) {
        return vault.token() == address(proj) && keccak256(abi.encode(vault.poolKey())) == firstPoolId;
    }

    function _tick() internal {
        vm.warp(clock);
        // BB-1 between actions: vault ETH only rises outside buyback and take
        if (address(vault).balance < lastVaultEth) {
            vBB1 = true;
            lastViolation = "BB-1 vault ETH fell outside buyback";
        }
        lastVaultEth = address(vault).balance;
    }

    function fund(uint256 amt) public {
        _tick();
        amt = bound(amt, 1, 500 ether);
        _send(amt);
    }

    /// @dev A dust deposit: 1 wei up to just over one epoch's minimum budget.
    function dust(uint256 amt) public {
        _tick();
        amt = bound(amt, 1, vault.MIN_BUDGET() + 1);
        _send(amt);
        nDust++;
    }

    /// @dev Brings the balance to the minimum budget less one wei, the minimum budget, or one wei more.
    function minLotEdge(uint256 k) public {
        _tick();
        uint256 target = vault.MIN_BUDGET() - 1 + k % 3;
        uint256 bal = address(vault).balance;
        if (bal >= target) return;
        _send(target - bal);
        nEdge++;
    }

    /// @dev ETH that reaches the vault without calling it: counts only from the next checkpoint.
    function forceEth(uint256 amt) public {
        _tick();
        amt = bound(amt, 1, 200 ether);
        vm.deal(address(vault), address(vault).balance + amt);
        totalFunded += amt;
        lastVaultEth = address(vault).balance;
        nForced++;
    }

    /// @dev The keeper spends one whole epoch's budget, one chunk an hour from the epoch's first slot, so the vault
    ///      ends with under 168 wei and an empty stretch follows unless someone funds it.
    function drainEpoch() public {
        uint256 origin = vault.epochOrigin();
        clock = origin + ((clock - origin) / 7 days + 1) * 7 days;
        _tick();
        for (uint256 i; i < 168; ++i) {
            _buyback(keeper, 0);
            clock += 1 hours;
            _tick();
        }
        nDrains++;
    }

    /// @dev Anyone records the balance (the public checkpoint).
    function poke() public {
        _tick();
        uint256 cur = _slotNow();
        uint256 pending = _mRefAt(cur);
        vault.checkpoint();
        _mAfterCheckpoint(pending, cur);
        nPoke++;
    }

    function _send(uint256 amt) internal {
        uint256 cur = _slotNow();
        uint256 pending = _mRefAt(cur);
        vm.deal(address(this), address(this).balance + amt);
        (bool ok,) = address(vault).call{value: amt}("");
        require(ok, "fund");
        totalFunded += amt;
        _mAfterCheckpoint(pending, cur);
        lastVaultEth = address(vault).balance;
    }

    // ------------------------------------------------------------------ the reference model

    function _slotNow() internal view returns (uint256) {
        return (clock - vault.epochOrigin()) / 1 hours;
    }

    /// @dev The lot slot `s` offered, from the balance recorded at the model's last checkpoint (no spend since).
    struct Lots {
        uint256 recordedEpoch; // epoch index the vault's snapshot belongs to, plus one
        uint256 recordedLot; // what each slot of that epoch offers
        uint256 freshLot; // what each slot of a later epoch offers
    }

    function _mLots() internal view returns (Lots memory l) {
        uint256 minLot = vault.MIN_LOT();
        l.recordedEpoch = vault.epochTag();
        uint256 budget = vault.epochBudget();
        uint256 spent = vault.epochSpent();
        l.recordedLot = Math.min(mBal, budget / 168);
        if (spent + l.recordedLot > budget) l.recordedLot = budget - spent;
        if (l.recordedLot < minLot) l.recordedLot = 0;
        l.freshLot = mBal >= 168 * minLot ? mBal / 168 : 0;
        if (l.freshLot < minLot) l.freshLot = 0;
    }

    function _mLot(Lots memory l, uint256 s) internal pure returns (uint256) {
        return s / 168 + 1 == l.recordedEpoch ? l.recordedLot : l.freshLot;
    }

    function _mOpenSlot() internal view returns (uint256) {
        return (uint256(vault.lastKeeperActivity()) + 72 hours - vault.epochOrigin()) / 1 hours;
    }

    /// @dev Walks every slot from the model's checkpoint to `slot`: one 1 % step per slot that ended unfilled while
    ///      the auction was open and offered a lot.
    function _mRefAt(uint256 slot) internal view returns (uint256 r) {
        r = mRef;
        if (r == 0) return 0;
        Lots memory l = _mLots();
        uint256 openSlot = _mOpenSlot();
        for (uint256 s = mSlot > openSlot ? mSlot : openSlot; s < slot && r > 1; ++s) {
            if (_mLot(l, s) != 0) r = r * 99 / 100;
        }
        if (r == 0) r = 1;
    }

    /// @dev Open slots since the model's checkpoint that offered a lot, and those that did not (read before a call).
    function _mCount(uint256 slot) internal view returns (uint256 used, uint256 empty) {
        Lots memory l = _mLots();
        uint256 openSlot = _mOpenSlot();
        for (uint256 s = mSlot > openSlot ? mSlot : openSlot; s < slot; ++s) {
            if (_mLot(l, s) != 0) used++;
            else empty++;
        }
    }

    /// @dev After a call that checkpoints without a fill: the pending steps are stored, the balance recorded.
    function _mAfterCheckpoint(uint256 pending, uint256 cur) internal {
        if (cur > mSlot) {
            mRef = pending;
            mSlot = cur;
        }
        mBal = address(vault).balance;
        _checkModel("a checkpoint");
    }

    function _checkModel(string memory where) internal {
        uint256 got = vault.refRate();
        if (got + got / 1e6 + 1 < mRef || got > mRef + mRef / 1e6 + 1 || vault.refSlot() != mSlot
                || vault.checkpointBalance() != mBal) {
            vBB7 = true;
            lastViolation = string.concat("BB-7 the stored reference left the model after ", where);
        }
        // bring rounding differences back in line so they do not grow
        mRef = got;
    }

    function warp(uint256 secs) public {
        clock += bound(secs, 1 minutes, 2 days);
        _tick();
    }

    /// @dev The keeper goes quiet for at least 72 hours, so the auction opens.
    function longSilence(uint256 extra) public {
        clock += 72 hours + extra % 1 days;
        _tick();
    }

    function trade(uint256 amt, bool buyProj) public {
        _tick();
        amt = bound(amt, 1e15, 20 ether);
        uint256 sell = amt * 1000;
        uint256 held = proj.balanceOf(trader);
        if (!buyProj && sell > held) sell = held;
        if (!buyProj && sell == 0) return;
        vm.prank(trader);
        if (buyProj) helper.swapExactIn{value: amt}(key, true, amt);
        else helper.swapExactIn(key, false, sell);
        nTrades++;
    }

    function donate(uint256 amt) public {
        _tick();
        amt = bound(amt, 1, 1000 ether);
        proj.mint(address(vault), amt);
        totalDonated += amt;
    }

    function buyback(uint256 who, uint256 minSeed) public {
        _tick();
        _buyback(who % 3 == 0 ? stranger : keeper, minSeed % 7 == 0 ? type(uint256).max / 2 : 0);
    }

    /// @dev A stranger takes the current slot's lot at a random point of the slot.
    function take(uint256 offset) public {
        clock += offset % 1 hours;
        _tick();
        _take();
    }

    /// @dev ADV-01 and R3-02 shape: a trader moves the pool right before a take. The auction price must not move.
    function sandwich(uint256 amt) public {
        _tick();
        amt = bound(amt, 1 ether, 60 ether);
        nSandwich++;
        (,,,, uint256 reqBefore) = vault.auction();
        uint256 held = proj.balanceOf(trader);
        vm.prank(trader);
        helper.swapExactIn{value: amt}(key, true, amt);
        uint256 bought = proj.balanceOf(trader) - held;
        (,,,, uint256 reqAfter) = vault.auction();
        if (reqAfter != reqBefore) {
            vBB7 = true;
            lastViolation = "BB-7 the auction price moved with the pool";
        }
        _take();
        // the back-run sells what the front-run bought
        if (bought == 0) return;
        vm.prank(trader);
        helper.swapExactIn(key, false, bought);
    }

    function _take() internal {
        (bool open, uint256 slot, uint256 lot, uint256 ref, uint256 req) = vault.auction();
        uint256 refBefore = vault.refRate();
        uint256 expectRef = _mRefAt(slot);
        (uint256 cUsed, uint256 cEmpty) = _mCount(slot);
        if (refBefore != 0 && (ref + ref / 1e6 + 1 < expectRef || ref > expectRef + expectRef / 1e6 + 1)) {
            vBB7 = true;
            lastViolation = "BB-7 the auction's reference left the model";
        }
        // a taker never delivers more than it holds: random fill points can lift the reference far past the
        // market, and then the slots go unfilled until the steps bring it back
        if (open && req > proj.balanceOf(stranger)) {
            nTooDear++;
            return;
        }
        uint256 lastKeeper = vault.lastKeeperActivity();
        uint256 epoch = (clock - vault.epochOrigin()) / vault.EPOCH();
        uint256 ethBefore = address(vault).balance;
        uint256 takerEth = stranger.balance;
        uint256 deadBefore = proj.balanceOf(DEAD);
        uint256 vaultProj = proj.balanceOf(address(vault));
        (uint160 sqrtBefore,,,) = StateLibrary.getSlot0(pm, key.toId());
        uint256 pmEth = address(pm).balance;
        vm.prank(stranger);
        try vault.take(type(uint256).max, 0) returns (uint256 lotGot, uint256 reqGot) {
            if (!open || lotGot != lot || reqGot != req) {
                vBB7 = true;
                lastViolation = "BB-7 a take differed from the quoted auction";
            }
            if (clock < lastKeeper + 72 hours || slot == lastTakeSlot) {
                vBB5 = true;
                lastViolation = "BB-5 a take while the keeper was active or twice in one slot";
            }
            // price bounds against this slot's reference, and the reference itself
            if (req < Math.mulDiv(lot, ref * vault.AUCTION_END_BPS(), 1e22)
                    || req > Math.mulDiv(lot, ref * vault.AUCTION_START_BPS(), 1e22) + 2) {
                vBB7 = true;
                lastViolation = "BB-7 auction price outside start and end multiples";
            }
            if (ref > refBefore || lot < vault.MIN_LOT()) {
                vBB7 = true;
                lastViolation = "BB-7 slot reference above the stored one, or a lot under MIN_LOT";
            }
            uint256 paid = Math.mulDiv(req, 1e18, lot);
            uint256 hi = Math.mulDiv(ref, 20_000, 10_000, Math.Rounding.Ceil);
            uint256 lo = Math.mulDiv(ref, 9_900, 10_000, Math.Rounding.Ceil);
            uint256 want = paid > hi ? hi : paid < lo ? lo : paid;
            if (want == 0) want = 1;
            if (vault.refRate() != want) {
                vBB7 = true;
                lastViolation = "BB-7 reference after a fill outside one step down and 2x up, or off the paid rate";
            }
            nSteppedSlots += cUsed;
            nEmptySlots += cEmpty;
            mRef = vault.refRate();
            mSlot = slot + 1;
            mBal = address(vault).balance;
            _checkModel("a fill");
            if (address(vault).balance != ethBefore - lot || stranger.balance != takerEth + lot) {
                vBB1 = true;
                lastViolation = "BB-1 auction ETH did not go to the taker as the lot";
            }
            if (proj.balanceOf(DEAD) - deadBefore != req || proj.balanceOf(address(vault)) != vaultProj) {
                vBB2 = true;
                lastViolation = "BB-2 auction tokens did not go straight to the dead address";
            }
            (uint160 sqrtAfter,,,) = StateLibrary.getSlot0(pm, key.toId());
            if (sqrtAfter != sqrtBefore || address(pm).balance != pmEth) {
                vBB7 = true;
                lastViolation = "BB-7 the auction touched the pool";
            }
            uint256 budget = vault.epochBudget();
            spentInEpoch[epoch] += lot;
            if (lot > budget / vault.CHUNKS_PER_EPOCH() || spentInEpoch[epoch] > budget || vault.epochSpent() > budget) {
                vBB3 = true;
                lastViolation = "BB-3 auction lot over the budget";
            }
            if (ref < refBefore) nAuctionStepped++;
            lastTakeSlot = slot;
            totalLots += lot;
            totalAuctionTokens += req;
            nAuctionFill++;
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            if (open) {
                vBB7 = true;
                lastViolation = string.concat("BB-7 an open auction refused a full delivery: ", vm.toString(err));
            }
            if (sel == BuybackVault.AuctionClosed.selector) nAuctionClosed++;
            else if (sel == BuybackVault.SlotFilled.selector) nSlotFilled++;
            else if (sel == BuybackVault.NoReferencePrice.selector) nNoReference++;
            else if (sel == BuybackVault.NothingToSpend.selector) nNothingToSpend++;
            else nOtherFail++;
            if (address(vault).balance != ethBefore) {
                vBB1 = true;
                lastViolation = "BB-1 failed take moved ETH";
            }
        }
        lastVaultEth = address(vault).balance;
    }

    function _buyback(address caller, uint256 minOut) internal returns (bool ok) {
        uint256 epoch = (clock - vault.epochOrigin()) / vault.EPOCH();
        uint256 cur = _slotNow();
        uint256 pending = _mRefAt(cur);
        (uint256 cUsed, uint256 cEmpty) = _mCount(cur);
        uint256 ethBefore = address(vault).balance;
        uint256 deadBefore = proj.balanceOf(DEAD);
        uint256 vaultProjBefore = proj.balanceOf(address(vault));
        vm.prank(caller);
        try vault.buyback(minOut) returns (uint256 ethIn, uint256 burned) {
            if (caller != keeper) {
                vBB5 = true;
                lastViolation = "BB-5 a non-keeper bought through the pool";
            }
            if (ethIn == 0) {
                // a keeper call with nothing to do: only liveness is recorded
                if (burned != 0 || address(vault).balance != ethBefore || proj.balanceOf(DEAD) != deadBefore
                        || vault.lastKeeperActivity() != clock) {
                    vBB6 = true;
                    lastViolation = "BB-6 an empty keeper call moved funds or did not record liveness";
                }
                nKeeperPing++;
                nSteppedSlots += cUsed;
                nEmptySlots += cEmpty;
                _mAfterCheckpoint(pending, cur);
                lastVaultEth = address(vault).balance;
                return true;
            }
            ok = true;
            uint256 budget = vault.epochBudget();
            if (ethBefore - address(vault).balance != ethIn) {
                vBB1 = true;
                lastViolation = "BB-1 ETH out differs from swap input";
            }
            if (proj.balanceOf(address(vault)) != 0 || proj.balanceOf(DEAD) - deadBefore != burned) {
                vBB2 = true;
                lastViolation = "BB-2 vault kept tokens or dead got a different amount";
            }
            uint256 bought = burned - vaultProjBefore;
            totalBought += bought;
            spentInEpoch[epoch] += ethIn;
            if (ethIn > budget / vault.CHUNKS_PER_EPOCH() || spentInEpoch[epoch] > budget || vault.epochSpent() > budget) {
                vBB3 = true;
                lastViolation = "BB-3 epoch or per-call budget exceeded";
            }
            if (lastSuccess != 0 && clock < lastSuccess + 1 hours) {
                vBB5 = true;
                lastViolation = "BB-5 two keeper buybacks inside one hour";
            }
            if (vault.refRate() != Math.mulDiv(bought, 1e18, ethIn) || vault.lastKeeperActivity() != clock) {
                vBB6 = true;
                lastViolation = "BB-6 a keeper fill did not record liveness and its own rate";
            }
            if (ethIn < vault.MIN_LOT()) {
                vBB3 = true;
                lastViolation = "BB-3 a keeper chunk under MIN_LOT";
            }
            nSteppedSlots += cUsed;
            nEmptySlots += cEmpty;
            mRef = vault.refRate();
            mSlot = cur + 1;
            mBal = address(vault).balance;
            _checkModel("a keeper fill");
            lastSuccess = clock;
            totalEthIn += ethIn;
            totalBurned += burned;
            nKeeperBuy++;
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            if (sel == BuybackVault.NotKeeper.selector) nNotKeeper++;
            else nOtherFail++;
            if (caller == keeper && (sel == BuybackVault.NothingToSpend.selector || sel == BuybackVault.EmptyFill.selector)) {
                vBB6 = true;
                lastViolation = "BB-6 a keeper call reverted for an empty or dust vault";
            }
            if (address(vault).balance != ethBefore) {
                vBB1 = true;
                lastViolation = "BB-1 failed buyback moved ETH";
            }
        }
        lastVaultEth = address(vault).balance;
    }

    function adminAttempts(uint256 seed) public {
        _tick();
        address caller = seed % 2 == 0 ? keeper : stranger;
        vm.prank(caller);
        try vault.setKeeper(caller) {
            vBB4 = true;
            lastViolation = "non-owner set the keeper";
        } catch {}
        vm.prank(caller);
        try vault.setToken(address(proj), key) {
            vBB4 = true;
            lastViolation = "BB-4 non-owner set the token";
        } catch {}
        vm.prank(owner);
        try vault.setToken(address(proj), key) {
            vBB4 = true;
            lastViolation = "BB-4 token set twice";
        } catch {}
        nAdminRefused++;
    }

    /// @dev The owner re-confirming the keeper must not restart the silence clock.
    function ownerResetsKeeper() public {
        _tick();
        uint256 before = vault.lastKeeperActivity();
        vm.prank(owner);
        vault.setKeeper(keeper);
        if (vault.lastKeeperActivity() != before) {
            vBB5 = true;
            lastViolation = "BB-5 owner configuration counted as keeper activity";
        }
    }
}
