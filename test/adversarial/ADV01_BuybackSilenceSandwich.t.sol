// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {BuybackVault} from "../../src/BuybackVault.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {AdvLP} from "./AdvUtils.sol";
import "../utils/PoolManagerArtifact.sol";

/// @notice ADV-01 regression. Every keeper call that does not revert records liveness, even on an empty vault or
///         inside the hour, so a live keeper never lapses. After 72 h of silence the public path is a falling-price
///         auction that reads no pool, so moving the pool around a public call changes nothing the vault pays.
contract ADV01_BuybackSilenceSandwich is Test {
    uint256 constant T0 = 1_800_000_000;
    IPoolManager pm;
    MockERC20 proj;
    BuybackVault vault;
    PoolKey key;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address attacker = makeAddr("attacker");

    function setUp() public {
        vm.warp(T0);
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        proj = new MockERC20("Project", "PROJ", 18);
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, uint160(Math.sqrt(uint256(1e5) << 192)));
        AdvLP lp = new AdvLP(pm);
        proj.mint(address(this), 1e30);
        proj.approve(address(lp), type(uint256).max);
        vm.deal(address(this), 1e24);
        lp.modify{value: 100 ether}(key, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 6.3245e21);
        vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(proj), key);
        vault.setKeeper(keeper);
        vm.stopPrank();
        proj.mint(attacker, 1e30);
        vm.prank(attacker);
        proj.approve(address(vault), type(uint256).max);
    }

    receive() external payable {}

    function test_ADV01_emptyVaultKeeperCallsKeepTheWindowClosed() public {
        for (uint256 h = 1; h <= 73; ++h) {
            vm.warp(T0 + h * 1 hours);
            vm.prank(keeper);
            (uint256 ethIn, uint256 burned) = vault.buyback(1);
            assertEq(ethIn + burned, 0);
        }
        assertEq(vault.lastKeeperActivity(), T0 + 73 hours, "each keeper call recorded");
        vm.deal(address(vault), 168 ether);
        vm.prank(attacker);
        vm.expectRevert(BuybackVault.NotKeeper.selector);
        vault.buyback(0);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 145 hours));
        vault.take(type(uint256).max, 0);
    }

    function test_ADV01_strangerWithoutKeeperFillHasNoReference() public {
        vm.deal(address(vault), 168 ether);
        vm.warp(T0 + 73 hours); // the keeper never called
        vm.prank(attacker);
        vm.expectRevert(BuybackVault.NoReferencePrice.selector);
        vault.take(type(uint256).max, 0);
    }

    function test_ADV01_poolMovedAroundAPublicCall_vaultPaysTheSame() public {
        vm.deal(address(vault), 168 ether);
        vm.warp(T0 + 1 hours);
        vm.prank(keeper);
        (uint256 kIn, uint256 kBurned) = vault.buyback(0);
        assertEq(kIn, 1 ether);
        // the keeper goes silent for 73 h; the auction opens with the keeper's fill rate as reference
        vm.warp(T0 + 74 hours + 20 minutes);
        (,,,, uint256 reqQuiet) = vault.auction();
        vm.deal(attacker, 20 ether);
        vm.startPrank(attacker);
        AdvLP alp = new AdvLP(pm);
        proj.approve(address(alp), type(uint256).max);
        alp.swapExactIn{value: 20 ether}(key, true, 20 ether); // the old front-run
        vm.expectCall(address(pm), "", 0);
        (uint256 lot, uint256 req) = vault.take(type(uint256).max, 0);
        vm.stopPrank();
        assertEq(req, reqQuiet, "the pool move did not change the auction price");
        assertEq(lot, 1 ether);
        assertGe(req, kBurned * vault.AUCTION_END_BPS() / 10_000, "at least the end multiple of the keeper rate");
    }

    function test_ADV01_strangerTakingTheSlotDoesNotSilenceTheKeeper() public {
        vm.deal(address(vault), 168 ether);
        vm.warp(T0 + 1 hours);
        vm.prank(keeper);
        vault.buyback(0);
        vm.warp(T0 + 74 hours);
        vm.prank(attacker);
        vault.take(type(uint256).max, 0); // a public fill takes this slot
        vm.prank(keeper);
        (uint256 ethIn,) = vault.buyback(1); // inside the hour of that fill: returns, records liveness
        assertEq(ethIn, 0);
        assertEq(vault.lastKeeperActivity(), T0 + 74 hours);
        vm.warp(T0 + 75 hours);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(BuybackVault.AuctionClosed.selector, T0 + 146 hours));
        vault.take(type(uint256).max, 0);
    }
}
