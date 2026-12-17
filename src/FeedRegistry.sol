// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IFeedRegistry} from "./interfaces/IFeedRegistry.sol";
import {IAggregatorV3} from "./interfaces/IAggregatorV3.sol";

/// @title FeedRegistry
/// @notice Add-only map from a token to its Chainlink USD feed and the oldest answer the escrow accepts.
///         Token `address(0)` is ETH. The owner may add a feed for a token that has none and may renounce;
///         a feed once set never changes and is never removed.
contract FeedRegistry is IFeedRegistry {
    /// @notice Upper bound on `maxAge`. Feeds on Robinhood Chain have a 24 h heartbeat; 3 days covers a
    ///         weekend for 24/5 equity feeds without letting a feed be registered as never stale.
    uint32 public constant MAX_FEED_AGE = 3 days;

    address public owner;
    mapping(address => Feed) internal _feeds;

    event FeedAdded(address indexed token, address indexed aggregator, uint32 maxAge);
    event OwnershipRenounced(address indexed previousOwner);

    error NotOwner();
    error FeedExists(address token);
    error ZeroAggregator();
    error NotAContract(address aggregator);
    error BadMaxAge(uint32 maxAge);
    error BadDecimals(uint8 decimals);

    constructor(address owner_) {
        owner = owner_;
    }

    function addFeed(address token, address aggregator, uint32 maxAge) external {
        if (msg.sender != owner) revert NotOwner();
        if (_feeds[token].aggregator != address(0)) revert FeedExists(token);
        if (aggregator == address(0)) revert ZeroAggregator();
        if (aggregator.code.length == 0) revert NotAContract(aggregator);
        if (maxAge == 0 || maxAge > MAX_FEED_AGE) revert BadMaxAge(maxAge);
        uint8 dec = IAggregatorV3(aggregator).decimals();
        if (dec == 0 || dec > 36) revert BadDecimals(dec);
        _feeds[token] = Feed({aggregator: aggregator, maxAge: maxAge});
        emit FeedAdded(token, aggregator, maxAge);
    }

    function renounceOwnership() external {
        if (msg.sender != owner) revert NotOwner();
        emit OwnershipRenounced(owner);
        owner = address(0);
    }

    function feedOf(address token) external view returns (address aggregator, uint32 maxAge) {
        Feed memory f = _feeds[token];
        return (f.aggregator, f.maxAge);
    }

    function hasFeed(address token) external view returns (bool) {
        return _feeds[token].aggregator != address(0);
    }
}
