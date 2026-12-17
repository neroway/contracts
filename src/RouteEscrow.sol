// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {Receiver} from "./Receiver.sol";
import {IFeedRegistry} from "./interfaces/IFeedRegistry.sol";
import {IAggregatorV3} from "./interfaces/IAggregatorV3.sol";
import {IStockVenue} from "./interfaces/IStockVenue.sol";

/// @title RouteEscrow
/// @notice Holds scheduled-route funds per route id and runs only orders the route's signer signed. A route id is
///         `keccak256(abi.encode(signer, salt))`. Funds enter through the route's Receiver (`collect`) and leave
///         through a signed order (`execute`). No owner, no pause, no upgrade, no protocol fee.
/// @dev The same bytecode runs on 4663, 42161 and 8453. Where `stockVenue` is zero, SWAP_STOCK and RESCUE revert.
contract RouteEscrow is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------ constants

    uint8 public constant SEND = 0;
    uint8 public constant SWAP_STOCK = 1;
    uint8 public constant SWEEP = 2;
    uint8 public constant RESCUE = 3;
    uint16 public constant BPS = 10_000;
    /// @notice Widest slippage a SWAP_STOCK order may sign, so the oracle floor always applies.
    uint16 public constant MAX_SLIPPAGE_BPS = 1_000;
    /// @notice Oldest feed answer SWAP_STOCK uses, whatever max age the registry accepted for the feed. Chainlink
    ///         feeds on Robinhood Chain update at least every 24 h; 26 h leaves two hours of slack.
    uint256 public constant SWAP_MAX_AGE = 26 hours;
    /// @notice After the sequencer comes back up, prices are refused for this long.
    uint256 public constant SEQUENCER_GRACE = 1 hours;

    bytes32 public constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 public constant NAME_HASH = keccak256("Neroway");
    bytes32 public constant VERSION_HASH = keccak256("1");
    bytes32 public constant ORDER_TYPEHASH = keccak256(
        "Order(bytes32 salt,uint8 index,uint8 kind,address token,address recipient,uint256 amount,address tokenOut,uint16 maxSlippageBps,uint256 minOut,uint64 notBefore,uint64 expiry,uint256 relayerFee)"
    );
    bytes32 public constant INVALIDATE_TYPEHASH = keccak256("Invalidate(bytes32 salt,uint8[] indices)");

    /// @dev Transient flag: ETH is accepted only while a Receiver pushes it during `collect`.
    bytes32 private constant ETH_GATE_SLOT = 0x6c1c5d4a7c3ad1a8ce5a5f3a49dc0f6f0f6aef9e2c5bb0b8d0c1a0b5f9e7d201;

    struct Order {
        bytes32 salt;
        uint8 index;
        uint8 kind; // 0 SEND, 1 SWAP_STOCK, 2 SWEEP, 3 RESCUE
        address token; // address(0) = ETH
        address recipient;
        uint256 amount; // type(uint256).max = whole balance minus relayerFee, SWEEP and RESCUE only
        address tokenOut;
        uint16 maxSlippageBps;
        uint256 minOut;
        uint64 notBefore;
        uint64 expiry;
        uint256 relayerFee; // paid in `token` to msg.sender
    }

    // ------------------------------------------------------------------ immutables and state

    address public immutable receiverImplementation;
    address public immutable stockVenue;
    address public immutable feedRegistry;
    address public immutable usdg;
    /// @notice Chainlink L2 sequencer uptime feed checked before every price read; zero where none is published.
    address public immutable sequencerUptimeFeed;
    /// @notice `extcodehash` of a deployed Receiver clone of this escrow.
    bytes32 public immutable receiverCodehash;

    /// @notice routeId => token => amount credited to the route.
    mapping(bytes32 => mapping(address => uint256)) public balanceOf;
    /// @notice routeId => bitmap of used order indices (0..255).
    mapping(bytes32 => uint256) public usedBitmap;

    // ------------------------------------------------------------------ events and errors

    event Collected(bytes32 indexed routeId, address indexed token, uint256 amount);
    event Executed(bytes32 indexed routeId, uint8 index, uint8 kind);
    event Invalidated(bytes32 indexed routeId, uint256 mask);

    error BadConfig();
    error EthNotAccepted();
    error StockTokenRefused(address token);
    error TooEarly(uint64 notBefore);
    error Expired(uint64 expiry);
    error BadKind(uint8 kind);
    error BadRecipient(address recipient);
    error IndexUsed(bytes32 routeId, uint8 index);
    error ZeroAmount();
    error InsufficientBalance(uint256 balance, uint256 amount, uint256 relayerFee);
    error EthTransferFailed(address to);
    error NoVenue();
    error BadTokenIn(address token);
    error BadTokenOut(address token);
    error BadSlippage(uint16 maxSlippageBps);
    error NoFeed(address token);
    error BadAnswer(address token, int256 answer);
    error StaleFeed(address token, uint256 updatedAt);
    error BelowMinimum(uint256 received, uint256 minimum);
    error EscrowHoldsStock(address token);
    error VenueInputMismatch();
    error NoIndices();
    error WholeBalanceNotAllowed(uint8 kind);
    error NotRescuable(address token);
    error SequencerDown();
    error SequencerGracePeriod(uint256 upSince);

    /// @param stockVenue_ StockVenue on Robinhood Chain, zero elsewhere.
    /// @param feedRegistry_ FeedRegistry on Robinhood Chain, zero elsewhere.
    /// @param usdg_ USDG on Robinhood Chain, zero elsewhere.
    /// @param sequencerUptimeFeed_ Chainlink sequencer uptime feed where one is published; zero otherwise. It gates
    ///        price reads only, so it needs the venue configuration; SEND, SWEEP and collect never depend on it.
    constructor(address stockVenue_, address feedRegistry_, address usdg_, address sequencerUptimeFeed_) {
        bool any = stockVenue_ != address(0) || feedRegistry_ != address(0) || usdg_ != address(0);
        bool all = stockVenue_ != address(0) && feedRegistry_ != address(0) && usdg_ != address(0);
        if (any && !all) revert BadConfig();
        if (sequencerUptimeFeed_ != address(0) && !all) revert BadConfig();
        stockVenue = stockVenue_;
        feedRegistry = feedRegistry_;
        usdg = usdg_;
        sequencerUptimeFeed = sequencerUptimeFeed_;
        address impl = address(new Receiver(address(this)));
        receiverImplementation = impl;
        // EIP-1167 runtime code of a clone of `impl`, as OpenZeppelin Clones deploys it.
        receiverCodehash =
            keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3"));
    }

    receive() external payable {
        bool open;
        bytes32 slot = ETH_GATE_SLOT;
        assembly ("memory-safe") {
            open := tload(slot)
        }
        if (!open) revert EthNotAccepted();
    }

    // ------------------------------------------------------------------ views

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    function routeIdOf(address signer, bytes32 salt) public pure returns (bytes32) {
        return keccak256(abi.encode(signer, salt));
    }

    /// @notice CREATE2 address of the route's Receiver; the same before and after it is deployed.
    function receiverOf(bytes32 routeId) public view returns (address) {
        return Clones.predictDeterministicAddress(receiverImplementation, routeId, address(this));
    }

    function isUsed(bytes32 routeId, uint8 index) external view returns (bool) {
        return usedBitmap[routeId] & (uint256(1) << index) != 0;
    }

    function hashOrder(Order calldata o) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                ORDER_TYPEHASH,
                o.salt,
                o.index,
                o.kind,
                o.token,
                o.recipient,
                o.amount,
                o.tokenOut,
                o.maxSlippageBps,
                o.minOut,
                o.notBefore,
                o.expiry,
                o.relayerFee
            )
        );
    }

    /// @notice The EIP-712 digest the route signer signs for `o`.
    function orderDigest(Order calldata o) public view returns (bytes32) {
        return _toTyped(hashOrder(o));
    }

    function invalidateDigest(bytes32 salt, uint8[] calldata indices) public view returns (bytes32) {
        return _toTyped(keccak256(abi.encode(INVALIDATE_TYPEHASH, salt, keccak256(abi.encodePacked(indices)))));
    }

    // ------------------------------------------------------------------ collect

    /// @notice Deploys the route's Receiver if absent and moves its whole ETH balance and its whole balance of each
    ///         listed token into the escrow, crediting the route by the measured balance growth.
    /// @dev Permissionless and repeatable; a second call credits only what arrived since. Each token is pulled and
    ///      measured on its own, so a token listed twice is credited once.
    function collect(bytes32 routeId, address[] calldata tokens) external nonReentrant {
        address receiver = receiverOf(routeId);
        if (receiver.code.length == 0) Clones.cloneDeterministic(receiverImplementation, routeId);
        _pull(routeId, receiver, address(0));
        for (uint256 i; i < tokens.length; ++i) {
            _pull(routeId, receiver, tokens[i]);
        }
    }

    function _pull(bytes32 routeId, address receiver, address token) internal {
        if (token != address(0) && _isStock(token)) revert StockTokenRefused(token);
        uint256 before = _selfBalance(token);
        if (token == address(0)) _setEthGate(true);
        Receiver(payable(receiver)).push(token);
        if (token == address(0)) _setEthGate(false);
        uint256 got = _selfBalance(token) - before;
        if (got != 0) {
            balanceOf[routeId][token] += got;
            emit Collected(routeId, token, got);
        }
    }

    /// @dev A token with a registered feed other than ETH and USDG is a swap output (a stock token). The escrow
    ///      never takes custody of one (ST-1).
    function _isStock(address token) internal view returns (bool) {
        if (feedRegistry == address(0) || token == usdg) return false;
        return IFeedRegistry(feedRegistry).hasFeed(token);
    }

    // ------------------------------------------------------------------ execute

    /// @notice Runs one signed order. Anyone may submit it; `msg.sender` receives the signed relayer fee.
    /// @dev No order pays the Receiver implementation, which answers only the escrow and has no route. SWAP_STOCK
    ///      and RESCUE send a stock token, so they also refuse a recipient that is a deployed Receiver of this
    ///      escrow, where `collect` could not take it; SEND to another route's Receiver stays allowed. Only SWEEP
    ///      and RESCUE may ask for the whole balance. Every order carries a slippage of at most `MAX_SLIPPAGE_BPS`.
    function execute(Order calldata o, bytes calldata sig) external nonReentrant {
        if (block.timestamp < o.notBefore) revert TooEarly(o.notBefore);
        if (block.timestamp > o.expiry) revert Expired(o.expiry);
        if (o.kind > RESCUE) revert BadKind(o.kind);
        if (o.maxSlippageBps > MAX_SLIPPAGE_BPS) revert BadSlippage(o.maxSlippageBps);
        if (o.recipient == address(0) || o.recipient == address(this) || o.recipient == receiverImplementation) {
            revert BadRecipient(o.recipient);
        }
        if ((o.kind == SWAP_STOCK || o.kind == RESCUE) && o.recipient.codehash == receiverCodehash) {
            revert BadRecipient(o.recipient);
        }
        if (o.amount == type(uint256).max && o.kind != SWEEP && o.kind != RESCUE) revert WholeBalanceNotAllowed(o.kind);

        address signer = ECDSA.recover(_toTyped(hashOrder(o)), sig);
        bytes32 routeId = routeIdOf(signer, o.salt);

        uint256 bit = uint256(1) << o.index;
        uint256 usedBits = usedBitmap[routeId];
        if (usedBits & bit != 0) revert IndexUsed(routeId, o.index);

        if (o.kind == RESCUE) {
            usedBitmap[routeId] = usedBits | bit;
            _rescue(routeId, o);
            emit Executed(routeId, o.index, o.kind);
            return;
        }

        uint256 bal = balanceOf[routeId][o.token];
        if (o.relayerFee > bal) revert InsufficientBalance(bal, o.amount, o.relayerFee);
        uint256 amount = o.amount == type(uint256).max ? bal - o.relayerFee : o.amount;
        if (amount == 0) revert ZeroAmount();
        if (amount > bal - o.relayerFee) revert InsufficientBalance(bal, amount, o.relayerFee);

        // effects
        usedBitmap[routeId] = usedBits | bit;
        balanceOf[routeId][o.token] = bal - amount - o.relayerFee;

        // interactions
        if (o.kind == SWAP_STOCK) {
            _swapStock(o, amount);
        } else {
            _transferOut(o.token, o.recipient, amount);
        }
        if (o.relayerFee != 0) _transferOut(o.token, msg.sender, o.relayerFee);

        emit Executed(routeId, o.index, o.kind);
    }

    /// @dev Moves a token that `collect` refuses straight from the route's Receiver to the signed recipient. The
    ///      escrow never holds it (ST-1) and no route balance changes.
    function _rescue(bytes32 routeId, Order calldata o) internal {
        if (o.token == address(0) || !_isStock(o.token)) revert NotRescuable(o.token);
        address receiver = receiverOf(routeId);
        if (receiver.code.length == 0) Clones.cloneDeterministic(receiverImplementation, routeId);
        uint256 bal = IERC20(o.token).balanceOf(receiver);
        if (o.relayerFee > bal) revert InsufficientBalance(bal, o.amount, o.relayerFee);
        uint256 amount = o.amount == type(uint256).max ? bal - o.relayerFee : o.amount;
        if (amount == 0) revert ZeroAmount();
        if (amount > bal - o.relayerFee) revert InsufficientBalance(bal, amount, o.relayerFee);
        Receiver(payable(receiver)).pushTo(o.token, o.recipient, amount);
        if (o.relayerFee != 0) Receiver(payable(receiver)).pushTo(o.token, msg.sender, o.relayerFee);
    }

    function _swapStock(Order calldata o, uint256 amount) internal {
        if (stockVenue == address(0)) revert NoVenue();
        if (o.token != address(0) && o.token != usdg) revert BadTokenIn(o.token);
        if (o.tokenOut == address(0) || o.tokenOut == usdg) revert BadTokenOut(o.tokenOut);

        uint256 oracleMin = _oracleMin(o.token, o.tokenOut, amount, o.maxSlippageBps);
        uint256 minEff = o.minOut > oracleMin ? o.minOut : oracleMin;

        IERC20 out = IERC20(o.tokenOut);
        uint256 escrowBefore = out.balanceOf(address(this));
        uint256 recipientBefore = out.balanceOf(o.recipient);
        uint256 inBefore = _selfBalance(o.token);

        if (o.token == address(0)) {
            IStockVenue(stockVenue).swap{value: amount}(address(0), o.tokenOut, amount, minEff, o.recipient);
        } else {
            IERC20(o.token).forceApprove(stockVenue, amount);
            IStockVenue(stockVenue).swap(o.token, o.tokenOut, amount, minEff, o.recipient);
        }

        // The venue must take exactly `amount`: nothing left behind uncredited, nothing taken beyond it.
        if (inBefore - _selfBalance(o.token) != amount) revert VenueInputMismatch();
        uint256 got = out.balanceOf(o.recipient) - recipientBefore;
        if (got < minEff) revert BelowMinimum(got, minEff);
        if (out.balanceOf(address(this)) != escrowBefore) revert EscrowHoldsStock(o.tokenOut);
    }

    /// @notice Oracle minimum: `amount * pIn / pOut * (10000 - maxSlippageBps) / 10000`, decimals aligned.
    function oracleMinimum(address tokenIn, address tokenOut, uint256 amount, uint16 maxSlippageBps)
        external
        view
        returns (uint256)
    {
        if (maxSlippageBps > MAX_SLIPPAGE_BPS) revert BadSlippage(maxSlippageBps);
        return _oracleMin(tokenIn, tokenOut, amount, maxSlippageBps);
    }

    function _oracleMin(address tokenIn, address tokenOut, uint256 amount, uint16 slip)
        internal
        view
        returns (uint256)
    {
        _checkSequencer();
        (uint256 pIn, uint8 fdIn) = _price(tokenIn);
        (uint256 pOut, uint8 fdOut) = _price(tokenOut);
        uint256 decIn = tokenIn == address(0) ? 18 : IERC20Metadata(tokenIn).decimals();
        uint256 decOut = IERC20Metadata(tokenOut).decimals();
        // out = amount * pIn / 10^(fdIn + decIn) * 10^(fdOut + decOut) / pOut
        uint256 up = uint256(fdOut) + decOut;
        uint256 down = uint256(fdIn) + decIn;
        uint256 fair = up >= down
            ? Math.mulDiv(amount, pIn * 10 ** (up - down), pOut)
            : Math.mulDiv(amount, pIn, pOut * 10 ** (down - up));
        return Math.mulDiv(fair, BPS - slip, BPS);
    }

    function _price(address token) internal view returns (uint256 price, uint8 decimals) {
        (address agg, uint32 maxAge) = IFeedRegistry(feedRegistry).feedOf(token);
        if (agg == address(0)) revert NoFeed(token);
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(agg).latestRoundData();
        if (answer <= 0) revert BadAnswer(token, answer);
        uint256 age = maxAge < SWAP_MAX_AGE ? maxAge : SWAP_MAX_AGE;
        if (updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > age) {
            revert StaleFeed(token, updatedAt);
        }
        return (uint256(answer), IAggregatorV3(agg).decimals());
    }

    /// @dev Chainlink sequencer uptime feed: answer 0 means up, `startedAt` is when the status last changed.
    function _checkSequencer() internal view {
        address feed = sequencerUptimeFeed;
        if (feed == address(0)) return;
        (, int256 answer, uint256 startedAt,,) = IAggregatorV3(feed).latestRoundData();
        if (answer != 0 || startedAt == 0) revert SequencerDown();
        if (block.timestamp - startedAt <= SEQUENCER_GRACE) revert SequencerGracePeriod(startedAt);
    }

    // ------------------------------------------------------------------ invalidate

    /// @notice Marks `indices` of the signer's route as used, so those orders never execute.
    function invalidate(bytes32 salt, uint8[] calldata indices, bytes calldata sig) external nonReentrant {
        if (indices.length == 0) revert NoIndices();
        address signer = ECDSA.recover(invalidateDigest(salt, indices), sig);
        bytes32 routeId = routeIdOf(signer, salt);
        uint256 mask;
        for (uint256 i; i < indices.length; ++i) {
            mask |= uint256(1) << indices[i];
        }
        usedBitmap[routeId] |= mask;
        emit Invalidated(routeId, mask);
    }

    // ------------------------------------------------------------------ internal

    function _toTyped(bytes32 structHash) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
    }

    function _transferOut(address token, address to, uint256 amount) internal {
        if (token == address(0)) {
            // No return data is copied, so a recipient cannot make the submitter pay for a large return blob.
            bool ok;
            assembly ("memory-safe") {
                ok := call(gas(), to, amount, 0, 0, 0, 0)
            }
            if (!ok) revert EthTransferFailed(to);
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    function _selfBalance(address token) internal view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
    }

    function _setEthGate(bool open) internal {
        bytes32 slot = ETH_GATE_SLOT;
        assembly ("memory-safe") {
            tstore(slot, open)
        }
    }
}
