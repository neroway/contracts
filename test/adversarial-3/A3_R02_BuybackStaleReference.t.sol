// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {BuybackVault} from "../../src/BuybackVault.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {AdvLP} from "../adversarial/AdvUtils.sol";
import "../utils/PoolManagerArtifact.sol";

/// @title R3-02 regression: the public fallback is a falling-price auction, not a pool swap held to a stale band
/// @notice After 72 h of keeper silence each hourly slot offers its lot; the price runs from 2.0x to 0.5x of the
///         reference rate over the slot and the auction reads no pool. Reproduced against the R3-02 cases:
///         (P1) after the token rises 8 % (or 2.5x) in ETH the auction still spends;
///         (P2) after a 40 % fall a competitive taker fills within about 1 % of the market;
///         (P3) a lone taker who always waits to the end of the slot pays at least 0.5x of that slot's reference,
///              and the reference falls at most 1 % per slot;
///         (P4) moving the pool, or calling from inside an unlock, never changes what the vault receives.
contract A3_R02_BuybackStaleReference is Test {
    using PoolIdLibrary for PoolKey;

    uint256 constant T0 = 1_800_000_000;
    uint256 constant BPS = 10_000;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IPoolManager pm;
    AdvLP market; // everyone else trading in the pool
    MockERC20 proj;
    BuybackVault vault;
    PoolKey key;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address taker = makeAddr("taker");

    function setUp() public {
        vm.warp(T0);
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        market = new AdvLP(pm);
        proj = new MockERC20("Project", "PROJ", 18);
        proj.mint(address(this), 1e30);
        proj.approve(address(market), type(uint256).max);
        vm.deal(address(this), 1e24);
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, _sqrt(1000e18)); // 1 ETH = 1000 PROJ
        // full range, about 100 ETH and 100,000 PROJ: the hourly chunk (1 ETH) is 1 % of the ETH side
        market.modify{value: 1e21}(key, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(3.1623e21));
        vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(proj), key);
        vault.setKeeper(keeper);
        vm.stopPrank();
        vm.deal(address(vault), 168 ether); // budget 168 ETH, 1 ETH per hour

        // one normal keeper fill sets the reference, then the keeper goes silent
        vm.prank(keeper);
        vault.buyback(0);
        // arbitrage brings the pool back to the market price after the keeper's own impact
        _moveSpotTo(1000e18);
        proj.mint(taker, 1e30);
        vm.prank(taker);
        proj.approve(address(vault), type(uint256).max);
    }

    receive() external payable {}

    /// @dev sqrtPriceX96 for `rateE18` PROJ per ETH (both 18 decimals).
    function _sqrt(uint256 rateE18) internal pure returns (uint160) {
        return uint160(Math.sqrt(Math.mulDiv(rateE18, 1 << 192, 1e18)));
    }

    function _spot() internal view returns (uint256) {
        (uint160 s,,,) = StateLibrary.getSlot0(pm, key.toId());
        return Math.mulDiv(Math.mulDiv(s, s, 1 << 96), 1e18, 1 << 96);
    }

    function _moveSpotTo(uint256 rateE18) internal {
        uint160 target = _sqrt(rateE18);
        (uint160 s,,,) = StateLibrary.getSlot0(pm, key.toId());
        if (target < s) market.swapTo{value: 1e21}(key, true, 1e21, target); // buy PROJ: fewer PROJ per ETH
        else if (target > s) market.swapTo(key, false, 1e27, target); // sell PROJ
    }

    /// @dev A competitive taker: in the current slot, takes as soon as the auction asks no more than the pool's
    ///      spot rate less `marginBps` (its fee, impact and profit). Returns false when the slot never gets there.
    function _takeAtMarket(uint256 marginBps) internal returns (bool filled, uint256 paidRate, uint256 marketRate) {
        (bool open, uint256 slot, uint256 lot, uint256 ref,) = vault.auction();
        if (!open) return (false, 0, 0);
        marketRate = _spot();
        uint256 target = marketRate * (BPS - marginBps) / BPS;
        uint256 slotStart = vault.epochOrigin() + slot * 1 hours;
        uint256 mT = target * BPS / ref;
        uint256 t = block.timestamp;
        if (mT < vault.AUCTION_START_BPS()) {
            if (mT < vault.AUCTION_END_BPS()) return (false, 0, marketRate);
            uint256 elapsed = (vault.AUCTION_START_BPS() - mT) * 1 hours / (vault.AUCTION_START_BPS() - vault.AUCTION_END_BPS()) + 1;
            if (slotStart + elapsed > t) t = slotStart + elapsed;
            if (t >= slotStart + 1 hours) return (false, 0, marketRate);
        }
        vm.warp(t);
        (,,,, uint256 req) = vault.auction();
        vm.prank(taker);
        vault.take(req, 0);
        return (true, req * 1e18 / lot, marketRate);
    }

    // ------------------------------------------------------------------ (P1) a rise no longer closes the fallback

    function test_R3_02a_tokenUp8pct_auctionSpendsEverySlot() public {
        _moveSpotTo(920e18); // the market re-prices PROJ 8 % higher in ETH while the keeper is away
        uint256 vaultEth = address(vault).balance;
        uint256 fills;
        for (uint256 h; h < 48; ++h) {
            vm.warp(T0 + 72 hours + h * 1 hours);
            (bool f, uint256 paid, uint256 mkt) = _takeAtMarket(100);
            if (f) {
                ++fills;
                assertLe(paid, mkt, "the taker pays no more than the market");
                assertGe(paid, mkt * 9_880 / BPS, "and within about 1 % of it");
            }
        }
        emit log_named_uint("slots filled out of 48 after an 8 % rise", fills);
        emit log_named_decimal_uint("vault ETH spent", vaultEth - address(vault).balance, 18);
        assertEq(fills, 48, "every slot filled");
        assertEq(vaultEth - address(vault).balance, 48 ether);
    }

    /// @notice The poisoned last keeper fill of R3-02a: the reference is inflated, the market is unchanged, and the
    ///         auction still fills at the market.
    function test_R3_02a_poisonedLastKeeperFill_auctionStillFillsAtMarket() public {
        vm.warp(T0 + 1 hours);
        _moveSpotTo(1250e18); // dump PROJ
        vm.prank(keeper);
        vault.buyback(990e18 * 997 / 1000);
        _moveSpotTo(1000e18); // buy it back
        emit log_named_decimal_uint("poisoned reference", vault.refRate(), 18);
        vm.warp(T0 + 1 hours + 72 hours);
        (bool f, uint256 paid, uint256 mkt) = _takeAtMarket(100);
        assertTrue(f, "filled in the first open slot");
        assertGe(paid, mkt * 9_880 / BPS);
        assertLe(paid, mkt);
    }

    /// @notice A 2.5x rise puts the market below the end price: the first slots go unfilled, each lowers the
    ///         reference by one step, and the auction fills again within a day.
    function test_R3_02a_tokenUp2point5x_reopensAfterUnfilledSlots() public {
        _moveSpotTo(400e18);
        uint256 vaultEth = address(vault).balance;
        uint256 firstFill = type(uint256).max;
        for (uint256 h; h < 48; ++h) {
            vm.warp(T0 + 72 hours + h * 1 hours);
            (bool f,,) = _takeAtMarket(100);
            if (f && firstFill == type(uint256).max) firstFill = h;
        }
        emit log_named_uint("unfilled slots before the first fill", firstFill);
        assertGt(firstFill, 0);
        assertLe(firstFill, 30, "open again within about a day");
        assertGt(vaultEth - address(vault).balance, 20 ether, "and spending every slot after that");
    }

    // ------------------------------------------------------------------ (P2) a fall: the fill tracks the market

    function test_R3_02b_tokenDown40pct_competitiveFillWithinOnePercent() public {
        uint256 ref = vault.refRate();
        _moveSpotTo(1400e18); // PROJ falls 40 % in ETH while the keeper is away
        vm.warp(T0 + 72 hours);
        uint256 d0 = proj.balanceOf(DEAD);
        (bool f, uint256 paid, uint256 mkt) = _takeAtMarket(100);
        assertTrue(f);
        uint256 shortBps = (mkt - paid) * BPS / mkt;
        emit log_named_decimal_uint("reference rate        ", ref, 18);
        emit log_named_decimal_uint("market rate           ", mkt, 18);
        emit log_named_decimal_uint("paid rate             ", paid, 18);
        emit log_named_decimal_uint("burn short of market, %", shortBps * 1e16, 18);
        emit log_named_decimal_uint("burned for 1 ETH      ", proj.balanceOf(DEAD) - d0, 18);
        assertLt(shortBps, 120, "within about 1 % of the market (was 32.5 % with the stale band)");
        assertGt(vault.refRate(), ref, "the reference follows the fill up");
    }

    /// @notice Control: market where the keeper left it.
    function test_R3_02_control_freshReference_fillNearMarket() public {
        vm.warp(T0 + 72 hours);
        (bool f, uint256 paid, uint256 mkt) = _takeAtMarket(100);
        assertTrue(f);
        assertLt((mkt - paid) * BPS / mkt, 120);
    }

    // ------------------------------------------------------------------ (P3) a lone patient taker

    function test_R3_02_P3_lonePatientTaker_boundedPerSlot() public {
        uint256 ref0 = vault.refRate();
        uint256 mkt = _spot();
        uint256 worst = type(uint256).max;
        for (uint256 h; h < 24; ++h) {
            uint256 slotEnd = T0 + 73 hours + h * 1 hours - 1;
            vm.warp(slotEnd);
            (,,, uint256 ref,) = vault.auction();
            vm.prank(taker);
            (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
            uint256 paid = req * 1e18 / lot;
            assertGe(paid, ref * vault.AUCTION_END_BPS() / BPS, "at least the end multiple of this slot's reference");
            assertGe(vault.refRate(), ref * 99 / 100, "the reference fell at most one step");
            if (paid < worst) worst = paid;
        }
        emit log_named_decimal_uint("market rate                    ", mkt, 18);
        emit log_named_decimal_uint("reference at the start         ", ref0, 18);
        emit log_named_decimal_uint("reference after 24 lone fills  ", vault.refRate(), 18);
        emit log_named_decimal_uint("worst paid rate of the 24      ", worst, 18);
        assertGe(vault.refRate(), ref0 * 78 / 100, "0.99^24 = 0.786");
    }

    // ------------------------------------------------------------------ (P4) no pool on the public path

    function test_R3_02_P4_poolMoveAndUnlockDoNotChangeThePrice() public {
        _moveSpotTo(1400e18);
        vm.warp(T0 + 72 hours + 20 minutes);
        (,,,, uint256 req) = vault.auction();
        // a 100 ETH push of the pool right before the call
        market.swapTo{value: 100 ether}(key, true, 100 ether, _sqrt(700e18));
        (,,,, uint256 reqPushed) = vault.auction();
        assertEq(reqPushed, req, "the pool move did not change the price");
        vm.expectCall(address(pm), "", 0);
        vm.prank(taker);
        (, uint256 paid) = vault.take(type(uint256).max, 0);
        assertEq(paid, req);
    }

    /// @notice From inside an unlock (flash accounting around the call) the auction pays the same.
    function test_R3_02_P4_insideAnUnlock_samePrice() public {
        _moveSpotTo(1400e18);
        vm.warp(T0 + 72 hours + 20 minutes);
        (,,,, uint256 req2) = vault.auction();
        UnlockTaker u = new UnlockTaker(pm, vault);
        proj.mint(address(u), 1e30);
        u.go();
        assertEq(u.paid(), req2);
    }
}

/// @notice Takes the auction lot from inside a PoolManager unlock.
contract UnlockTaker is IUnlockCallback {
    IPoolManager immutable pm;
    BuybackVault immutable vault;
    uint256 public paid;

    constructor(IPoolManager pm_, BuybackVault v) {
        pm = pm_;
        vault = v;
    }

    receive() external payable {}

    function go() external {
        IERC20(vault.token()).approve(address(vault), type(uint256).max);
        pm.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        (, paid) = vault.take(type(uint256).max, 0);
        return "";
    }
}
