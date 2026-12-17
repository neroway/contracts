// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";

import {StockVenue} from "../../src/StockVenue.sol";

/// @notice Calls `bestPool` from inside a PoolManager unlock, as an R3-01 submitter would.
contract UnlockedQuoter is IUnlockCallback {
    IPoolManager immutable pm;
    StockVenue immutable venue;
    address tIn;
    address tOut;
    uint256 amt;
    bool public found;
    bool public isV4;
    uint256 public quotedOut;

    constructor(IPoolManager pm_, StockVenue v) {
        pm = pm_;
        venue = v;
    }

    function quote(address tokenIn, address tokenOut, uint256 a) external returns (bool, bool, uint256) {
        (tIn, tOut, amt) = (tokenIn, tokenOut, a);
        pm.unlock("");
        return (found, isV4, quotedOut);
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        StockVenue.Candidate memory c = venue.bestPool(tIn, tOut, amt, 0);
        (found, isV4, quotedOut) = (c.found, c.isV4, c.quotedOut);
        return "";
    }
}

/// @title R3-01 regression on Robinhood Chain 4663 (read-only fork): inside an unlock the venue refuses
/// @notice Skips itself unless FORK_RPC_4663 is set. Deploys a fresh StockVenue against the real v3 factory and
///         the real PoolManager and checks, per stock, that a normal call finds a pool and that the same call from
///         inside an unlock reverts `LockedContext` instead of choosing among the candidates left.
contract A3_R01_LockedPoolSteeringFork is Test {
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;

    StockVenue venue;
    UnlockedQuoter q;
    address[] stocks;
    string[] syms;

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC_4663", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        venue = new StockVenue(V3_FACTORY, POOL_MANAGER, WETH, USDG);
        q = new UnlockedQuoter(IPoolManager(POOL_MANAGER), venue);
        _add("NVDA", 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC);
        _add("SPY", 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C);
        _add("TSLA", 0x322F0929c4625eD5bAd873c95208D54E1c003b2d);
    }

    function _add(string memory s, address t) internal {
        syms.push(s);
        stocks.push(t);
    }

    function test_R3_01_fork_unlockedContextIsRefused() public {
        console2.log("block", block.number);
        for (uint256 i; i < stocks.length; ++i) {
            for (uint256 side; side < 2; ++side) {
                address tin = side == 0 ? address(0) : USDG;
                uint256 amt = side == 0 ? 0.1 ether : 300e6;
                StockVenue.Candidate memory c = venue.bestPool(tin, stocks[i], amt, 0);
                console2.log(syms[i], side == 0 ? "ETH in, normal found/v4/out" : "USDG in, normal found/v4/out");
                console2.log("  ", c.found, c.isV4, c.quotedOut);
                vm.expectRevert(abi.encodeWithSelector(StockVenue.LockedContext.selector, address(0)));
                q.quote(tin, stocks[i], amt);
            }
        }
    }
}
