// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {StockVenue} from "../../src/StockVenue.sol";
import {AdvVenueBase, AdvLP} from "../adversarial/AdvUtils.sol";

/// @title R3-03 regression: a spare candidate costs every swap at most QUOTE_GAS, and nothing when it is priced
///        past the limit
/// @notice The attack initialised the seven v4 candidates the honest pool does not occupy and laddered dust positions
///         along the path, so each quote ran until its gas allowance was spent. QUOTE_GAS is now 300,000 (about twice
///         the most a real quote used on Robinhood Chain, 136,267 gas), so the residual is at most that per spare
///         candidate; a candidate whose spot price is already past the order's limit is skipped without a quote.
contract A3_R03_QuoteGasSink is AdvVenueBase {
    uint256 internal constant AMOUNT = 10 ether;
    uint16 internal constant SLIP = 300;
    uint256 internal constant RUNGS = 300;

    AdvLP internal sinkLP;
    bytes32 internal rid;

    function setUp() public override {
        super.setUp();
        rid = _routeId(signer, salt);
        _fund(esc, rid, address(0), 2 * AMOUNT);
        sinkLP = new AdvLP(pm);
        nvda.approve(address(sinkLP), type(uint256).max);
        weth.approve(address(sinkLP), type(uint256).max);
        weth.deposit{value: 1000 ether}();
    }

    function _ladder(address inSide, uint24 fee, int24 s, uint256 minOut) internal {
        PoolKey memory k = _key2(inSide, fee, s);
        bool zfo = inSide < address(nvda);
        int24 limitTick = TickMath.getTickAtSqrtPrice(sv.priceLimit(zfo, AMOUNT, minOut));
        int24 span = int24(int256(RUNGS + 2)) * s;
        int24 start = zfo ? ((limitTick + span) / s) * s : ((limitTick - span) / s) * s;
        // zeroForOne walks down: start one wei below the top rung's upper tick, so the top rung is active (the
        // venue skips a candidate with no active liquidity). oneForZero walks up from the bottom rung's lower tick.
        pm.initialize(k, zfo ? TickMath.getSqrtPriceAtTick(start) - 1 : TickMath.getSqrtPriceAtTick(start));
        for (uint256 i; i < RUNGS; ++i) {
            int24 a = zfo ? start - int24(int256(i + 1)) * s : start + int24(int256(i)) * s;
            // the active top rung also needs a little of the input side (ETH sent, the rest refunded)
            sinkLP.modify{value: i == 0 ? 1 ether : 0}(k, a, a + s, int256(1e9));
        }
    }

    function _key2(address inSide, uint24 fee, int24 s) internal view returns (PoolKey memory k) {
        k = _k(address(nvda), fee, s);
        if (inSide != address(0)) {
            (address c0, address c1) = inSide < address(nvda) ? (inSide, address(nvda)) : (address(nvda), inSide);
            k.currency0 = Currency.wrap(c0);
            k.currency1 = Currency.wrap(c1);
        }
    }

    function _execGas(uint8 index) internal returns (uint256 used, uint256 out) {
        RouteEscrow.Order memory o = _swapOrder(index, address(0), address(nvda), AMOUNT, SLIP);
        bytes memory sig = _sign(esc, o, signerPk);
        uint256 before = nvda.balanceOf(alice);
        vm.prank(relayer);
        uint256 g = gasleft();
        esc.execute(o, sig);
        used = g - gasleft();
        out = nvda.balanceOf(alice) - before;
    }

    function test_R3_03_sevenSinkPools_boundedByQuoteGas() public {
        uint256 snap = vm.snapshotState();
        (uint256 baseGas, uint256 baseOut) = _execGas(0);
        vm.revertToState(snap);

        uint256 minEff = esc.oracleMinimum(address(0), address(nvda), AMOUNT, SLIP);
        (uint24[4] memory fees, int24[4] memory sp) = sv.v4Pairs();
        for (uint256 i; i < 4; ++i) {
            _ladder(address(weth), fees[i], sp[i], minEff);
            if (fees[i] != 3000) _ladder(address(0), fees[i], sp[i], minEff); // 3000 native is the honest pool
        }
        (uint256 sinkGas, uint256 sinkOut) = _execGas(0);
        emit log_named_uint("execute gas, honest pools only  ", baseGas);
        emit log_named_uint("execute gas, with 7 sink pools  ", sinkGas);
        emit log_named_uint("extra gas per sink candidate    ", (sinkGas - baseGas) / 7);
        assertEq(sinkOut, baseOut, "the user's fill is unchanged: the sinks are skipped");
        assertLe(sinkGas - baseGas, 7 * 330_000, "at most QUOTE_GAS (300,000) plus the reads per sink");
    }

    /// @notice Sinks whose spot is already past the order's price limit are not quoted at all.
    function test_R3_03_sinksPastTheLimit_areNotQuoted() public {
        uint256 snap = vm.snapshotState();
        (uint256 baseGas, uint256 baseOut) = _execGas(0);
        vm.revertToState(snap);

        uint256 minEff = esc.oracleMinimum(address(0), address(nvda), AMOUNT, SLIP);
        (uint24[4] memory fees, int24[4] memory sp) = sv.v4Pairs();
        for (uint256 i; i < 4; ++i) {
            _pastLimit(address(weth), fees[i], sp[i], minEff);
            if (fees[i] != 3000) _pastLimit(address(0), fees[i], sp[i], minEff);
        }
        (uint256 sinkGas, uint256 sinkOut) = _execGas(0);
        emit log_named_uint("extra gas per sink past the limit", (sinkGas - baseGas) / 7);
        assertEq(sinkOut, baseOut);
        assertLe(sinkGas - baseGas, 7 * 30_000, "only the slot0 and liquidity reads");
    }

    /// @dev A pool initialised just past the order's price limit, with liquidity in range.
    function _pastLimit(address inSide, uint24 fee, int24 s, uint256 minOut) internal {
        PoolKey memory k = _key2(inSide, fee, s);
        bool zfo = inSide < address(nvda);
        int24 limitTick = TickMath.getTickAtSqrtPrice(sv.priceLimit(zfo, AMOUNT, minOut));
        int24 at = zfo ? ((limitTick - 4 * s) / s) * s : ((limitTick + 4 * s) / s) * s;
        pm.initialize(k, TickMath.getSqrtPriceAtTick(at));
        sinkLP.modify{value: 1 ether}(k, at - 2 * s, at + 2 * s, int256(1e12));
    }
}
