// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {FeedRegistry} from "../../src/FeedRegistry.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {AdvLP} from "./AdvUtils.sol";

/// @notice ADV-02 regression on a Robinhood Chain (4663) fork at the latest block: a one-tick pool in an unused tier
///         does not take the NVDA pool choice. Real PoolManager, real v3 factory,
///         real feeds and the real NVDA token. Skipped unless FORK_RPC_4663 is set.
contract ADV02_PoolHijackDoS_Fork is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant ETH_FEED = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address constant USDG_FEED = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    address constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address constant NVDA_FEED = 0x321A36e441DfBadA01Aa6f9884F14a344E133D1F;

    IPoolManager pm = IPoolManager(POOL_MANAGER);
    RouteEscrow escrow;
    StockVenue venue;
    uint256 pk = 0xA11CE;
    bytes32 salt = keccak256("adv02-fork");
    address attacker = makeAddr("adv02-attacker");
    address alice = makeAddr("adv02-recipient");

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC_4663", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        FeedRegistry registry = new FeedRegistry(address(this));
        registry.addFeed(address(0), ETH_FEED, 3 days);
        registry.addFeed(USDG, USDG_FEED, 3 days);
        registry.addFeed(NVDA, NVDA_FEED, 3 days);
        venue = new StockVenue(V3_FACTORY, POOL_MANAGER, WETH, USDG);
        escrow = new RouteEscrow(address(venue), address(registry), USDG, address(0));
    }

    function test_ADV02_fork_oneTickPoolDoesNotWinRealNvdaChoice() public {
        uint256 amountIn = 0.05 ether;
        uint256 minEff = escrow.oracleMinimum(address(0), NVDA, amountIn, 300);
        StockVenue.Candidate memory honest = venue.bestPool(address(0), NVDA, amountIn, minEff);
        assertTrue(honest.found, "an honest pool exists");
        emit log_named_uint("honest choice is v4 (1) or v3 (0)", honest.isV4 ? 1 : 0);
        emit log_named_uint("honest choice fee", honest.isV4 ? honest.key.fee : 0);
        emit log_named_address("honest v3 pool", honest.v3Pool);
        emit log_named_uint("honest in-range liquidity", honest.liquidity);

        bytes32 rid = keccak256(abi.encode(vm.addr(pk), salt));
        vm.deal(escrow.receiverOf(rid), amountIn);
        escrow.collect(rid, new address[](0));
        RouteEscrow.Order memory o = RouteEscrow.Order({
            salt: salt,
            index: 0,
            kind: 1,
            token: address(0),
            recipient: alice,
            amount: amountIn,
            tokenOut: NVDA,
            maxSlippageBps: 300,
            minOut: 0,
            notBefore: uint64(block.timestamp - 60),
            expiry: uint64(block.timestamp + 1 days),
            relayerFee: 0
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, escrow.orderDigest(o));
        bytes memory sig = abi.encodePacked(r, s, v);

        // (A baseline execute is left out: the public RPC serves only the last ~128 blocks, about 13 s.)

        // Find an unused native-ETH/NVDA v4 tier (widest spacing first: fewer empty bitmap words to walk on a
        // remote fork). When every standard tier already exists, take one the venue did not choose.
        uint24[4] memory fees = [uint24(10_000), 3000, 500, 100];
        int24[4] memory sps = [int24(200), 60, 10, 1];
        PoolKey memory k;
        bool picked;
        for (uint256 i; i < 4 && !picked; ++i) {
            PoolKey memory cand =
                PoolKey(Currency.wrap(address(0)), Currency.wrap(NVDA), fees[i], sps[i], IHooks(address(0)));
            (uint160 sp,,,) = pm.getSlot0(cand.toId());
            if (sp == 0) {
                k = cand;
                picked = true;
            }
        }
        vm.deal(attacker, 1_000 ether);
        vm.startPrank(attacker);
        AdvLP lp = new AdvLP(pm);
        int24 t;
        if (picked) {
            // Price the new pool at a usable tick at or above the oracle price, exactly on the tick.
            uint256 fairRaw = escrow.oracleMinimum(address(0), NVDA, 1 ether, 0);
            uint160 sqrtFair = uint160(Math.sqrt(Math.mulDiv(fairRaw, 1 << 192, 1 ether)));
            t = TickMath.getTickAtSqrtPrice(sqrtFair);
            t = (t / k.tickSpacing + 1) * k.tickSpacing;
            pm.initialize(k, TickMath.getSqrtPriceAtTick(t));
        } else {
            emit log("every standard ETH/NVDA v4 tier exists; using an existing tier the venue did not choose");
            uint24[4] memory pref = [uint24(100), 500, 10_000, 3000];
            int24[4] memory prefSp = [int24(1), 10, 200, 60];
            for (uint256 i; i < 4 && !picked; ++i) {
                if (honest.isV4 && honest.key.fee == pref[i]) continue;
                k = PoolKey(Currency.wrap(address(0)), Currency.wrap(NVDA), pref[i], prefSp[i], IHooks(address(0)));
                picked = true;
            }
            // push its price down to the lower edge of its current spacing, so a one-spacing position from there
            // holds ETH only yet counts as in range
            (, int24 cur,,) = pm.getSlot0(k.toId());
            t = cur / k.tickSpacing * k.tickSpacing;
            if (cur < 0 && cur % k.tickSpacing != 0) t -= k.tickSpacing;
            lp.swapTo{value: 10 ether}(k, true, 10 ether, TickMath.getSqrtPriceAtTick(t));
            (, cur,,) = pm.getSlot0(k.toId());
            assertEq(cur, t, "pool parked on the tick boundary");
        }
        emit log_named_uint("attacker tier fee", k.fee);
        uint256 e0 = attacker.balance;
        lp.modify{value: 900 ether}(k, t, t + k.tickSpacing, int256(uint256(honest.liquidity) * 11 / 10 + 1));
        vm.stopPrank();
        emit log_named_decimal_uint("attacker ETH parked", e0 - attacker.balance, 18);

        StockVenue.Candidate memory now_ = venue.bestPool(address(0), NVDA, amountIn, minEff);
        assertFalse(now_.isV4 && now_.key.fee == k.fee && now_.key.tickSpacing == k.tickSpacing, "attacker pool loses");
        assertEq(now_.quotedOut, honest.quotedOut, "the honest quote is unchanged");
        escrow.execute(o, sig);
        assertGe(IERC20Metadata(NVDA).balanceOf(alice), minEff, "the order fills");
    }
}
