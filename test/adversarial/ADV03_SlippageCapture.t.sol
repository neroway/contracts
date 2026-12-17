// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {AdvVenueBase, AdvLP} from "./AdvUtils.sol";

/// @notice ADV-03 regression. A pool parked just above the oracle floor no longer fills the order: the venue takes the
///         candidate with the best quoted output, so the deep pool fills and the attacker earns only the signed fee.
contract ADV03_SlippageCapture is AdvVenueBase {
    address internal attacker = makeAddr("attacker");

    function test_ADV03_floorPricedPoolLosesToTheDeepPool() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(esc, rid, address(0), 10.001 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 10 ether, 300);
        o.relayerFee = 0.001 ether;
        bytes memory sig = _sign(esc, o, signerPk);

        uint256 snap = vm.snapshotState();
        vm.prank(relayer);
        esc.execute(o, sig);
        uint256 honestOut = nvda.balanceOf(alice);
        vm.revertToState(snap);

        vm.deal(attacker, 100 ether);
        nvda.mint(attacker, 5_000e18);
        uint256 e0 = attacker.balance;
        uint256 n0 = nvda.balanceOf(attacker);
        vm.startPrank(attacker);
        AdvLP lp = new AdvLP(pm);
        nvda.approve(address(lp), type(uint256).max);
        PoolKey memory k = _k(address(nvda), 100, 1);
        uint160 sp = _sqrt(uint256(2000) * 9700 * 1002, uint256(180) * 10_000 * 1000);
        pm.initialize(k, sp);
        int24 t = TickMath.getTickAtSqrtPrice(sp);
        lp.modify{value: 10 ether}(k, t - 40, t + 1, 1e23);
        esc.execute(o, sig);
        lp.modify(k, t - 40, t + 1, -1e23);
        vm.stopPrank();

        assertEq(nvda.balanceOf(alice), honestOut, "the user gets the deep-pool fill");
        int256 gainUsd = int256(_usd(attacker.balance, nvda.balanceOf(attacker))) - int256(_usd(e0, n0));
        assertLe(gainUsd, int256(_usd(0.001 ether, 0)), "the attacker keeps at most the signed fee");
    }
}
