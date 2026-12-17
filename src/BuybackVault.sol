// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

/// @title BuybackVault
/// @notice Receives fee ETH and spends it on the project token in hourly chunks of at most a 168th of the epoch
///         budget, and every token it gets goes to the dead address.
///         Keeper path: the keeper calls `buyback` hourly; the vault buys through its Uniswap v4 pool and burns its
///         whole token balance. Every keeper call that does not revert records that the keeper is alive.
///         Auction path: once the keeper has been silent for 72 hours, each hourly slot offers the chunk (the lot)
///         to anyone in a falling-price auction. The taker delivers project tokens straight to the dead address and
///         receives the lot in ETH. The price runs from `AUCTION_START_BPS` down to `AUCTION_END_BPS` of the
///         reference rate over the slot, and it reads no pool.
///         Reference rate: project tokens per ETH of the last fill, keeper (bought / spent) or auction (paid /
///         lot). An auction fill moves it down by at most `REF_STEP_BPS` and up by at most `AUCTION_START_BPS`,
///         and every slot of an open auction that offered a lot of at least `MIN_LOT` and ended unfilled lowers it
///         by `REF_STEP_BPS`, so a rally cannot close the auction for good. Slots with no lot never move it.
///         ETH leaves only as keeper swap input or as an auction lot paid against tokens delivered to the dead
///         address. Owner: set token and pool once, set the keeper.
contract BuybackVault is IUnlockCallback, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant BUYBACK_INTERVAL = 1 hours;
    uint256 public constant EPOCH = 7 days;
    uint256 public constant CHUNKS_PER_EPOCH = 168;
    uint256 public constant KEEPER_SILENCE = 72 hours;
    /// @notice Highest pool fee `setToken` accepts (1 %, in pips).
    uint24 public constant MAX_POOL_FEE = 10_000;
    /// @notice Auction price at the start of a slot, in basis points of the reference rate (2.0x).
    uint256 public constant AUCTION_START_BPS = 20_000;
    /// @notice Auction price at the end of a slot, in basis points of the reference rate (0.5x).
    uint256 public constant AUCTION_END_BPS = 5_000;
    /// @notice Most the reference rate falls per slot: once for each unfilled slot that offered a lot, at most once
    ///         per fill. A fill raises it by at most `AUCTION_START_BPS`.
    uint256 public constant REF_STEP_BPS = 100;
    /// @notice Smallest keeper chunk or auction lot (0.001 ETH). A smaller one is nothing to spend.
    uint256 public constant MIN_LOT = 1e15;
    /// @notice Smallest balance taken as an epoch budget (168 lots of `MIN_LOT`); a smaller one waits for more.
    uint256 public constant MIN_BUDGET = CHUNKS_PER_EPOCH * MIN_LOT;
    uint256 private constant SLOTS_PER_EPOCH = EPOCH / BUYBACK_INTERVAL;
    uint256 private constant BPS = 10_000;

    IPoolManager public immutable poolManager;
    address public immutable owner;

    address public keeper;
    address public token;
    PoolKey internal _poolKey;

    /// @notice Start of epoch 0 and of slot 0 (set with the token).
    uint64 public epochOrigin;
    /// @notice Index of the epoch whose budget is recorded, plus one (zero before the first buyback).
    uint64 public epochTag;
    uint64 public lastBuyback;
    uint64 public lastKeeperActivity;
    /// @notice First slot whose end can lower `refRate`: the slot after the last fill, or the slot of the last
    ///         checkpoint.
    uint64 public refSlot;
    /// @notice Index of the slot of the last auction fill, plus one (zero before the first).
    uint64 public lastAuctionSlot;
    /// @notice Vault balance at the last checkpoint: whether the slots since then offered a lot is judged from it.
    uint128 public checkpointBalance;
    /// @notice Vault balance at the first buyback of the current epoch.
    uint256 public epochBudget;
    uint256 public epochSpent;
    /// @notice Reference rate: project tokens (raw) per 1 ETH, scaled by 1e18, of the last fill (zero before the
    ///         first keeper fill).
    uint256 public refRate;

    event TokenSet(address indexed token, bytes32 poolId);
    event KeeperSet(address indexed keeper);
    event Burned(uint256 ethIn, uint256 bought, uint256 burned);
    event AuctionFilled(uint256 indexed slot, address indexed taker, uint256 lot, uint256 tokensBurned, uint256 newRefRate);

    error NotOwner();
    error NotKeeper();
    error NotManager();
    error TokenAlreadySet();
    error TokenNotSet();
    error BadPool();
    error NothingToSpend();
    error BelowMinimum(uint256 bought, uint256 minOut);
    error Overspend(uint256 paid, uint256 spend);
    error NoReferencePrice();
    error EmptyFill();
    error AuctionClosed(uint256 opensAt);
    error SlotFilled(uint256 slot);
    error AboveMaximum(uint256 required, uint256 maxTokens);
    error ShortDelivery(uint256 delivered, uint256 required);
    error PayoutFailed();
    error LotBelowMinimum(uint256 lot, uint256 minLot);

    constructor(address poolManager_, address owner_) {
        poolManager = IPoolManager(poolManager_);
        owner = owner_;
    }

    /// @notice Takes ETH and records it for the auction from this moment on (a checkpoint).
    receive() external payable {
        if (token != address(0)) _checkpoint();
    }

    // ------------------------------------------------------------------ owner

    /// @notice Sets the project token and its native-ETH v4 pool, once. The pool has no hook and a static fee of
    ///         at most `MAX_POOL_FEE`, so the ETH a buyback spends goes to the swap and not to fees or a hook.
    function setToken(address token_, PoolKey calldata key) external {
        if (msg.sender != owner) revert NotOwner();
        if (token != address(0)) revert TokenAlreadySet();
        if (token_ == address(0)) revert BadPool();
        if (Currency.unwrap(key.currency0) != address(0) || Currency.unwrap(key.currency1) != token_) revert BadPool();
        if (address(key.hooks) != address(0) || key.fee > MAX_POOL_FEE) revert BadPool();
        (uint160 sqrtP,,,) = poolManager.getSlot0(key.toId());
        if (sqrtP == 0) revert BadPool();
        token = token_;
        _poolKey = key;
        epochOrigin = uint64(block.timestamp);
        lastKeeperActivity = uint64(block.timestamp);
        checkpointBalance = uint128(address(this).balance);
        emit TokenSet(token_, PoolId.unwrap(key.toId()));
    }

    /// @notice Replaces the keeper. It does not count as keeper activity: only a keeper call does, so the owner
    ///         cannot hold the auction closed by re-setting an idle keeper.
    function setKeeper(address keeper_) external {
        if (msg.sender != owner) revert NotOwner();
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    function poolKey() external view returns (PoolKey memory) {
        return _poolKey;
    }

    // ------------------------------------------------------------------ keeper path

    /// @notice ETH the next buyback or auction lot would spend, given the current epoch state; zero below `MIN_LOT`.
    function nextSpend() public view returns (uint256 spend) {
        if (token == address(0)) return 0;
        spend = _lotNow();
    }

    /// @notice Keeper only: buys the project token with the next chunk and burns the vault's whole token balance.
    /// @dev Records the keeper as alive. When it is too soon or the chunk is below `MIN_LOT` it returns (0, 0)
    ///      instead of reverting, so that record is kept. Sets the reference rate to this fill's own rate.
    function buyback(uint256 minOut) external nonReentrant returns (uint256 ethIn, uint256 burned) {
        if (token == address(0)) revert TokenNotSet();
        if (msg.sender != keeper || keeper == address(0)) revert NotKeeper();
        // the steps of the auction that was open until now are applied before the silence clock moves
        _checkpoint();
        lastKeeperActivity = uint64(block.timestamp);
        if (lastBuyback != 0 && block.timestamp < uint256(lastBuyback) + BUYBACK_INTERVAL) return (0, 0);

        (uint64 tag, uint256 budget, uint256 spent) = _epochState();
        uint256 spend = _spendFor(budget, spent, address(this).balance);
        if (spend < MIN_LOT) return (0, 0);

        // The epoch snapshot is written only by a call that spends.
        epochTag = tag;
        epochBudget = budget;

        uint256 bought;
        (ethIn, bought) = abi.decode(poolManager.unlock(abi.encode(spend)), (uint256, uint256));
        if (ethIn == 0 || bought == 0) revert EmptyFill();
        if (bought < minOut) revert BelowMinimum(bought, minOut);

        epochSpent = spent + ethIn;
        lastBuyback = uint64(block.timestamp);
        uint256 rate = Math.mulDiv(bought, 1e18, ethIn);
        refRate = rate == 0 ? 1 : rate;
        refSlot = uint64(_currentSlot() + 1);

        burned = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(DEAD, burned);
        checkpointBalance = uint128(address(this).balance);
        emit Burned(ethIn, bought, burned);
    }

    // ------------------------------------------------------------------ auction path

    /// @notice Records the vault balance the auction counts from now on, after applying the steps of the slots
    ///         since the last record. ETH that arrives without calling the vault (a forced transfer or a deposit
    ///         credited by the chain) counts only from the next record; anyone may make one.
    function checkpoint() external nonReentrant {
        if (token == address(0)) revert TokenNotSet();
        _checkpoint();
    }

    /// @notice The auction as it stands now. `open` is false while the keeper is active, before the first keeper
    ///         fill, when this slot was already filled or when the lot is below `MIN_LOT`.
    /// @return open whether `take` would accept a delivery of `required` now
    /// @return slot the current slot index
    /// @return lot ETH the slot offers (zero below `MIN_LOT`)
    /// @return ref the reference rate for this slot, after one step for every unfilled slot that offered a lot
    /// @return required project tokens (raw) a taker delivers to the dead address for the lot now
    function auction()
        public
        view
        returns (bool open, uint256 slot, uint256 lot, uint256 ref, uint256 required)
    {
        if (token == address(0)) return (false, 0, 0, 0, 0);
        slot = _currentSlot();
        if (refRate == 0) return (false, slot, 0, 0, 0);
        ref = _refAt(slot);
        lot = _lotNow();
        uint256 elapsed = block.timestamp - (uint256(epochOrigin) + slot * BUYBACK_INTERVAL);
        uint256 mBps = AUCTION_START_BPS - (AUCTION_START_BPS - AUCTION_END_BPS) * elapsed / BUYBACK_INTERVAL;
        required = Math.mulDiv(Math.mulDiv(lot, ref, 1e18, Math.Rounding.Ceil), mBps, BPS, Math.Rounding.Ceil);
        open = block.timestamp >= uint256(lastKeeperActivity) + KEEPER_SILENCE && lastAuctionSlot != slot + 1
            && lot != 0 && required != 0;
    }

    /// @notice Takes this slot's lot: delivers the required project tokens from the caller straight to the dead
    ///         address and pays the lot in ETH to the caller. Needs an approval of at least `required`.
    /// @param maxTokens most project tokens the caller agrees to deliver
    /// @param minLot least ETH the caller agrees to receive (the lot changes at an epoch boundary)
    function take(uint256 maxTokens, uint256 minLot) external nonReentrant returns (uint256 lot, uint256 required) {
        if (token == address(0)) revert TokenNotSet();
        uint256 opensAt = uint256(lastKeeperActivity) + KEEPER_SILENCE;
        if (block.timestamp < opensAt) revert AuctionClosed(opensAt);
        if (refRate == 0) revert NoReferencePrice();
        uint256 slot;
        uint256 ref;
        (, slot, lot, ref, required) = auction();
        if (lastAuctionSlot == slot + 1) revert SlotFilled(slot);
        if (lot == 0) revert NothingToSpend();
        if (lot < minLot) revert LotBelowMinimum(lot, minLot);
        if (required == 0) revert EmptyFill();
        if (required > maxTokens) revert AboveMaximum(required, maxTokens);

        // effects
        (uint64 tag, uint256 budget, uint256 spent) = _epochState();
        epochTag = tag;
        epochBudget = budget;
        epochSpent = spent + lot;
        lastBuyback = uint64(block.timestamp);
        lastAuctionSlot = uint64(slot + 1);
        uint256 newRef = Math.mulDiv(required, 1e18, lot);
        uint256 capRate = Math.mulDiv(ref, AUCTION_START_BPS, BPS, Math.Rounding.Ceil);
        uint256 floorRate = Math.mulDiv(ref, BPS - REF_STEP_BPS, BPS, Math.Rounding.Ceil);
        if (newRef > capRate) newRef = capRate;
        if (newRef < floorRate) newRef = floorRate;
        if (newRef == 0) newRef = 1;
        refRate = newRef;
        refSlot = uint64(slot + 1);
        checkpointBalance = uint128(address(this).balance - lot);

        // interactions
        IERC20 t = IERC20(token);
        uint256 before = t.balanceOf(DEAD);
        t.safeTransferFrom(msg.sender, DEAD, required);
        uint256 delivered = t.balanceOf(DEAD) - before;
        if (delivered < required) revert ShortDelivery(delivered, required);
        bool ok;
        assembly ("memory-safe") {
            ok := call(gas(), caller(), lot, 0, 0, 0, 0)
        }
        if (!ok) revert PayoutFailed();
        emit AuctionFilled(slot, msg.sender, lot, delivered, newRef);
    }

    // ------------------------------------------------------------------ internal

    function _currentSlot() internal view returns (uint256) {
        return (block.timestamp - uint256(epochOrigin)) / BUYBACK_INTERVAL;
    }

    /// @dev Applies the steps of the slots since `refSlot` to `refRate` and records the balance from now on.
    function _checkpoint() internal {
        uint256 slot = _currentSlot();
        uint256 from = refSlot;
        if (slot > from) {
            uint256 r = refRate;
            if (r != 0) {
                uint256 n = _usableSlots(from, slot);
                if (n != 0) refRate = _stepDown(r, n);
            }
            refSlot = uint64(slot);
        }
        checkpointBalance = uint128(address(this).balance);
    }

    /// @dev The reference for `slot`: `refRate` lowered once for every slot from `refSlot` to `slot` that offered a lot.
    function _refAt(uint256 slot) internal view returns (uint256) {
        uint256 from = refSlot;
        if (slot <= from) return refRate;
        return _stepDown(refRate, _usableSlots(from, slot));
    }

    /// @dev Slots in [from, to) that ended unfilled while the auction was open and offered a lot of at least
    ///      `MIN_LOT`, judged from the balance recorded at the last checkpoint. No spend happens inside that range
    ///      (every spend is a checkpoint), so the recorded epoch offers one lot in all its slots and every later
    ///      epoch starts fresh from the recorded balance.
    function _usableSlots(uint256 from, uint256 to) internal view returns (uint256 n) {
        uint256 openSlot = (uint256(lastKeeperActivity) + KEEPER_SILENCE - uint256(epochOrigin)) / BUYBACK_INTERVAL;
        if (from < openSlot) from = openSlot;
        if (from >= to) return 0;
        uint256 bal = checkpointBalance;
        uint256 e = from / SLOTS_PER_EPOCH;
        if (e + 1 == epochTag) {
            uint256 end = (e + 1) * SLOTS_PER_EPOCH;
            if (end > to) end = to;
            if (_spendFor(epochBudget, epochSpent, bal) >= MIN_LOT) n = end - from;
            from = end;
        }
        if (from < to && bal >= MIN_BUDGET) n += to - from;
    }

    /// @dev `r` lowered by `REF_STEP_BPS` `n` times, never below 1 for a nonzero `r`.
    function _stepDown(uint256 r, uint256 n) internal pure returns (uint256) {
        uint256 f = (BPS - REF_STEP_BPS) * 1e14; // per-step factor, 1e18 scale
        uint256 acc = 1e18;
        while (n != 0 && acc != 0) {
            if (n & 1 != 0) acc = Math.mulDiv(acc, f, 1e18);
            f = Math.mulDiv(f, f, 1e18);
            n >>= 1;
        }
        uint256 out = Math.mulDiv(r, acc, 1e18);
        return out == 0 && r != 0 ? 1 : out;
    }

    /// @dev The epoch the current time falls in, with its recorded budget, or a fresh snapshot of the balance when
    ///      no buyback has spent in this epoch yet. A balance below `MIN_BUDGET` is no budget: it waits for more.
    function _epochState() internal view returns (uint64 tag, uint256 budget, uint256 spent) {
        tag = uint64((block.timestamp - epochOrigin) / EPOCH) + 1;
        if (tag == epochTag) return (tag, epochBudget, epochSpent);
        uint256 bal = address(this).balance;
        return (tag, bal >= MIN_BUDGET ? bal : 0, 0);
    }

    /// @dev The lot or chunk now, zero when below `MIN_LOT`.
    function _lotNow() internal view returns (uint256 lot) {
        (, uint256 budget, uint256 spent) = _epochState();
        lot = _spendFor(budget, spent, address(this).balance);
        if (lot < MIN_LOT) lot = 0;
    }

    function _spendFor(uint256 budget, uint256 spent, uint256 bal) internal pure returns (uint256 spend) {
        uint256 cap = budget / CHUNKS_PER_EPOCH;
        spend = bal < cap ? bal : cap;
        if (spent + spend > budget) spend = budget - spent;
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotManager();
        uint256 spend = abi.decode(raw, (uint256));
        PoolKey memory key = _poolKey;
        BalanceDelta delta = poolManager.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(spend),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            ""
        );
        int128 a0 = delta.amount0();
        int128 a1 = delta.amount1();
        uint256 paid = a0 < 0 ? uint256(uint128(-a0)) : 0;
        uint256 got = a1 > 0 ? uint256(uint128(a1)) : 0;
        if (paid > spend) revert Overspend(paid, spend);
        if (paid > 0) poolManager.settle{value: paid}();
        if (got > 0) poolManager.take(key.currency1, address(this), got);
        return abi.encode(paid, got);
    }
}
