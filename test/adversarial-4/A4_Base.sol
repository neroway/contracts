// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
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

/// @notice Shared setup for the round-4 BuybackVault review: the real v4 PoolManager, one hookless 0.3 % ETH/PROJ
///         pool at 1000 PROJ per ETH (about 100 ETH a side, full range), the vault with token and keeper set at T0.
abstract contract A4Base is Test {
    using PoolIdLibrary for PoolKey;

    uint256 internal constant T0 = 1_800_000_000;
    uint256 internal constant H = 1 hours;
    uint256 internal constant BPS = 10_000;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// @dev 168 keeper chunks of exactly 1e15 wei: the keeper spends all of it in epoch 0.
    uint256 internal constant DRAIN_BUDGET = 0.168 ether;
    /// @dev The slot the auction opens in after `_keeperDrainsEpoch0AndDies`: last keeper call at slot 167, plus 72.
    uint256 internal constant OPEN_SLOT = 239;

    IPoolManager internal pm;
    AdvLP internal market; // everyone else trading in the pool
    MockERC20 internal proj;
    BuybackVault internal vault;
    PoolKey internal key;
    address internal owner = makeAddr("owner");
    address internal keeper = makeAddr("keeper");
    address internal taker = makeAddr("taker"); // competitive takers: fill as soon as the price is under the market
    address internal attacker = makeAddr("attacker");
    address internal operator = makeAddr("operator"); // the weekly treasury script that funds the vault

    function setUp() public virtual {
        vm.warp(T0);
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        market = new AdvLP(pm);
        proj = new MockERC20("Project", "PROJ", 18);
        proj.mint(address(this), 1e30);
        proj.approve(address(market), type(uint256).max);
        vm.deal(address(this), 1e24);
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, _sqrt(1000e18));
        market.modify{value: 1e21}(key, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(3.1623e21));
        vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(proj), key);
        vault.setKeeper(keeper);
        vm.stopPrank();
        proj.mint(taker, 1e30);
        proj.mint(attacker, 1e30);
        vm.prank(taker);
        proj.approve(address(vault), type(uint256).max);
        vm.prank(attacker);
        proj.approve(address(vault), type(uint256).max);
        vm.deal(operator, 1e24);
        vm.deal(attacker, 1 ether);
    }

    receive() external payable {}

    // ------------------------------------------------------------------ helpers

    function _sqrt(uint256 rateE18) internal pure returns (uint160) {
        return uint160(Math.sqrt(Math.mulDiv(rateE18, 1 << 192, 1e18)));
    }

    /// @dev Pool spot, PROJ per ETH scaled by 1e18: "the market".
    function _spot() internal view returns (uint256) {
        (uint160 s,,,) = StateLibrary.getSlot0(pm, key.toId());
        return Math.mulDiv(Math.mulDiv(s, s, 1 << 96), 1e18, 1 << 96);
    }

    function _moveSpotTo(uint256 rateE18) internal {
        uint160 target = _sqrt(rateE18);
        (uint160 s,,,) = StateLibrary.getSlot0(pm, key.toId());
        if (target < s) market.swapTo{value: 1e21}(key, true, 1e21, target);
        else if (target > s) market.swapTo(key, false, 1e27, target);
    }

    function _fund(address from, uint256 amount) internal {
        vm.prank(from);
        (bool ok,) = address(vault).call{value: amount}("");
        require(ok, "fund");
    }

    function _slotStart(uint256 slot) internal view returns (uint256) {
        return uint256(vault.epochOrigin()) + slot * H;
    }

    /// @dev The keeper buys every hour of epoch 0 (168 calls) and spends the whole budget, then stops for good.
    ///      An honest way to reach "vault empty, keeper silent": the next epoch starts with 0 wei.
    function _keeperDrainsEpoch0AndDies() internal returns (uint256 ref0) {
        _fund(operator, DRAIN_BUDGET);
        for (uint256 i; i < 168; ++i) {
            vm.warp(T0 + i * H);
            vm.prank(keeper);
            (uint256 e,) = vault.buyback(0);
            assertEq(e, 1e15);
        }
        assertEq(address(vault).balance, 0, "vault drained by honest keeper fills");
        _moveSpotTo(1000e18); // arbitrage after the keeper's buys: the market is 1000 PROJ per ETH
        ref0 = vault.refRate();
    }

    /// @dev A competitive taker in the current slot: takes at the first second the auction asks no more than the
    ///      market less `marginBps`, or at once if it already does. Returns false if the slot never gets there.
    function _takeAtMarket(address who, uint256 marginBps)
        internal
        returns (bool filled, uint256 lot, uint256 req, uint256 mkt)
    {
        (bool open, uint256 slot,, uint256 ref,) = vault.auction();
        mkt = _spot();
        if (!open) return (false, 0, 0, mkt);
        uint256 target = mkt * (BPS - marginBps) / BPS;
        uint256 slotStart = _slotStart(slot);
        uint256 mT = target * BPS / ref;
        uint256 t = block.timestamp;
        if (mT < vault.AUCTION_START_BPS()) {
            if (mT < vault.AUCTION_END_BPS()) return (false, 0, 0, mkt);
            uint256 elapsed = (vault.AUCTION_START_BPS() - mT) * H
                / (vault.AUCTION_START_BPS() - vault.AUCTION_END_BPS()) + 1;
            if (slotStart + elapsed > t) t = slotStart + elapsed;
            if (t >= slotStart + H) return (false, 0, 0, mkt);
        }
        vm.warp(t);
        vm.prank(who);
        (lot, req) = vault.take(type(uint256).max, 0);
        filled = true;
    }

    /// @dev ETH value lost by the vault on one fill: the lot less what the burned tokens are worth at the market.
    function _shortfall(uint256 lot, uint256 req, uint256 mkt) internal pure returns (uint256) {
        uint256 worth = Math.mulDiv(req, 1e18, mkt);
        return worth < lot ? lot - worth : 0;
    }
}
