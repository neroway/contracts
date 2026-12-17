// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {AdvVenueBase, AdvLP} from "./AdvUtils.sol";

/// @notice ADV-02 regression. A one-tick, one-sided position in a fresh pool no longer wins the pool choice: the venue
///         quotes every candidate for the actual input and takes the best output, so the honest pool fills.
contract ADV02_PoolHijackDoS is AdvVenueBase {
    address internal attacker = makeAddr("attacker");

    function test_ADV02_oneTickPositionNoLongerBlocksSwaps() public {
        bytes32 rid = _routeId(signer, salt);
        _fund(esc, rid, address(0), 10 ether);
        RouteEscrow.Order memory o = _swapOrder(0, address(0), address(nvda), 10 ether, 300);
        bytes memory sig = _sign(esc, o, signerPk);
        uint256 minEff = esc.oracleMinimum(address(0), address(nvda), 10 ether, 300);

        uint256 snap = vm.snapshotState();
        vm.prank(relayer);
        esc.execute(o, sig);
        uint256 honestOut = nvda.balanceOf(alice);
        vm.revertToState(snap);

        vm.deal(attacker, 100 ether);
        nvda.mint(attacker, 1_000e18);
        vm.startPrank(attacker);
        AdvLP lp = new AdvLP(pm);
        nvda.approve(address(lp), type(uint256).max);
        PoolKey memory k = _k(address(nvda), 100, 1);
        uint160 sp = _sqrt(2000, 180);
        pm.initialize(k, sp);
        int24 t = TickMath.getTickAtSqrtPrice(sp);
        lp.modify{value: 10 ether}(k, t, t + 1, int256(HONEST_L * 11 / 10));
        vm.stopPrank();

        StockVenue.Candidate memory c = sv.bestPool(address(0), address(nvda), 10 ether, minEff);
        assertTrue(c.isV4 && c.key.fee == 3000 && c.key.tickSpacing == 60, "the honest pool wins");

        vm.prank(relayer);
        esc.execute(o, sig);
        assertEq(nvda.balanceOf(alice), honestOut, "same fill as without the attacker pool");
    }
}
