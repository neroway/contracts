// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./A2Base.sol";
import {BuybackVault} from "../../src/BuybackVault.sol";

contract A2Sandwicher is A2V4Helper {
    constructor(IPoolManager p) A2V4Helper(p) {}

    function run(BuybackVault vault, PoolKey memory key, uint256 frontEth)
        external
        returns (uint256 quoted, uint256 paid, uint256 lot)
    {
        (,,,, quoted) = vault.auction();
        BalanceDelta d = swapExactIn(key, true, frontEth); // buy the token, push its price up
        IERC20(Currency.unwrap(key.currency1)).approve(address(vault), type(uint256).max);
        (lot, paid) = vault.take(type(uint256).max, 0); // the public path is now the auction
        uint256 left = uint256(uint128(d.amount1())) - paid;
        swapExactIn(key, false, left); // sell the rest back
    }
}

/// M-2: after 72 h of keeper silence the public path is a falling-price auction that reads no pool, so a sandwich
/// around it cannot change what the vault receives.
contract A2_M2BuybackSandwich is A2Base {
    BuybackVault vault;
    A2Token tkn;
    PoolKey key;
    address owner = makeAddr("vaultOwner");
    address keeper = makeAddr("keeper");

    function setUp() public override {
        super.setUp();
        tkn = new A2Token("TKN", 18);
        key = _key(address(tkn), 3000, 60);
        pm.initialize(key, TickMath.getSqrtPriceAtTick(69082)); // ~1000 TKN per ETH
        A2V4Helper lp = new A2V4Helper(pm);
        vm.deal(address(lp), 1_000 ether);
        tkn.mint(address(lp), 1_000_000e18);
        lp.liquidity(key, -887220, 887220, 3.16e21); // ~100 ETH and ~100,000 TKN, full range
        vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(tkn), key);
        vault.setKeeper(keeper);
        vm.stopPrank();
        vm.deal(address(vault), 336 ether); // epoch budget 336 ETH -> 2 ETH per hourly chunk
    }

    /// Regression: a pool pushed 60 ETH right before the public call does not move the price the vault gets.
    function test_M2a_sandwichDoesNotMoveTheAuctionPrice() public {
        uint256 t = vm.getBlockTimestamp();
        vm.prank(keeper);
        vault.buyback(0); // the keeper's fill sets the reference rate
        t += 73 hours;
        vm.warp(t);
        A2Sandwicher s = new A2Sandwicher(pm);
        vm.deal(address(s), 60 ether);
        uint256 deadBefore = tkn.balanceOf(0x000000000000000000000000000000000000dEaD);
        (uint256 quoted, uint256 paid, uint256 lot) = s.run(vault, key, 60 ether);
        assertEq(paid, quoted, "the vault got the price quoted before the pool move");
        assertEq(lot, 2 ether);
        assertEq(tkn.balanceOf(0x000000000000000000000000000000000000dEaD) - deadBefore, paid);
    }

    /// Regression: hourly keeper calls on an empty vault record liveness, so the public path stays closed.
    function test_M2b_keeperKeepsExclusivityWhileVaultIsEmpty() public {
        vm.deal(address(vault), 0);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 h; h < 72; ++h) {
            t += 1 hours;
            vm.warp(t);
            vm.prank(keeper);
            (uint256 ethIn,) = vault.buyback(0);
            assertEq(ethIn, 0);
        }
        vm.deal(address(vault), 336 ether);
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(BuybackVault.NotKeeper.selector);
        vault.buyback(0);
        vm.prank(makeAddr("anyone"));
        vm.expectPartialRevert(BuybackVault.AuctionClosed.selector);
        vault.take(type(uint256).max, 0);
        vm.prank(keeper);
        (uint256 kIn,) = vault.buyback(0);
        assertEq(kIn, 2 ether, "the keeper buys first");
    }
}
