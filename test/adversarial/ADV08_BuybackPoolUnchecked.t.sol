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

/// @notice ADV-08. `setToken` checks only the currencies and that the pool is initialized. It accepts any static
///         LP fee up to 100 % and any hook address. With a 100 %-fee pool every buyback pays the whole chunk to the
///         pool's LPs as fees and burns nothing; whoever holds that liquidity (the owner here) collects the ETH.
/// @notice ADV-08 regression. `setToken` refuses a pool with a hook or a fee above 1 %.
contract ADV08_BuybackPoolUnchecked is Test {
    IPoolManager pm;
    MockERC20 proj;
    address owner = makeAddr("owner");

    function setUp() public {
        vm.warp(1_800_000_000);
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        proj = new MockERC20("Project", "PROJ", 18);
    }

    function test_ADV08_hundredPercentFeePoolRefused() public {
        PoolKey memory key =
            PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 1_000_000, 60, IHooks(address(0)));
        pm.initialize(key, uint160(Math.sqrt(uint256(1e5) << 192)));
        BuybackVault vault = new BuybackVault(address(pm), owner);
        vm.prank(owner);
        vm.expectRevert(BuybackVault.BadPool.selector);
        vault.setToken(address(proj), key);
        assertEq(vault.token(), address(0), "no token set");
    }
}
