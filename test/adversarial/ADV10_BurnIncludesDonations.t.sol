// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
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

/// @notice ADV-10. BB-2 says DEAD receives exactly the amount bought. `buyback` burns the vault's whole token
///         balance, so any token sent to the vault is burned too and the `Burned` event overstates the buy.
/// @notice ADV-10 regression. The vault still burns its whole token balance (BB-2 reads "the vault
///         holds no token after a buyback"), and the Burned event now reports the amount bought apart from the
///         amount burned, so a donation can no longer be read as bought.
contract ADV10_BurnIncludesDonations is Test {
    event Burned(uint256 ethIn, uint256 bought, uint256 burned);

    function test_ADV10_eventSeparatesBoughtFromDonation() public {
        vm.warp(1_800_000_000);
        IPoolManager pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        MockERC20 proj = new MockERC20("Project", "PROJ", 18);
        PoolKey memory key =
            PoolKey(Currency.wrap(address(0)), Currency.wrap(address(proj)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, uint160(Math.sqrt(uint256(1e5) << 192)));
        AdvLP lp = new AdvLP(pm);
        proj.mint(address(this), 1e30);
        proj.approve(address(lp), type(uint256).max);
        vm.deal(address(this), 1e24);
        lp.modify{value: 100 ether}(key, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 6.3245e21);

        address owner = makeAddr("owner");
        BuybackVault vault = new BuybackVault(address(pm), owner);
        vm.startPrank(owner);
        vault.setToken(address(proj), key);
        vault.setKeeper(owner);
        vm.stopPrank();
        vm.deal(address(vault), 168 ether);
        proj.mint(address(vault), 1_000_000e18);

        vm.recordLogs();
        vm.prank(owner);
        (, uint256 burned) = vault.buyback(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 bought;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == Burned.selector) (, bought,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
        }
        assertEq(burned, bought + 1_000_000e18, "burned = bought + donation");
        assertGt(bought, 0);
        assertLt(bought, 1_000_000e18, "bought reports the pool fill only");
        assertEq(proj.balanceOf(address(vault)), 0);
    }

    receive() external payable {}
}
