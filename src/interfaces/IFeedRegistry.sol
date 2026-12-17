// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Add-only map from a token to its USD price feed. Token `address(0)` stands for ETH.
interface IFeedRegistry {
    struct Feed {
        address aggregator;
        uint32 maxAge;
    }

    function feedOf(address token) external view returns (address aggregator, uint32 maxAge);

    function hasFeed(address token) external view returns (bool);
}
