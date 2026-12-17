// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Compiles the real Uniswap v4 PoolManager (exact pragma 0.8.26) so tests can deploy it with
// deployCode("PoolManager.sol:PoolManager", abi.encode(owner)) without importing it.
import {PoolManager} from "v4-core/PoolManager.sol";
