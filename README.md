# Neroway contracts

Solidity sources of Neroway as deployed on Robinhood Chain, Arbitrum and Base. Every file in `src/` is the exact source
the explorers verified, and every address below is an exact match on Sourcify.

| Contract | Chains | Address |
| :--- | :--- | :--- |
| RouteEscrow | Robinhood Chain (4663), Arbitrum (42161), Base (8453) | [`0x5f400b0e0A3D8Aa6d5f4C89A917b7701729d33ab`](https://repo.sourcify.dev/4663/0x5f400b0e0A3D8Aa6d5f4C89A917b7701729d33ab) |
| Receiver (implementation) | Robinhood Chain, Arbitrum, Base | [`0x015Dc9d245AC5D3F19D36E5056c52Dc1369d17eB`](https://repo.sourcify.dev/4663/0x015Dc9d245AC5D3F19D36E5056c52Dc1369d17eB) |
| FeedRegistry | Robinhood Chain | [`0x362D8985B08E59B28Ac93b66BBa6F4A3F1424373`](https://robinhoodchain.blockscout.com/address/0x362D8985B08E59B28Ac93b66BBa6F4A3F1424373) |
| StockVenue | Robinhood Chain | [`0x8A35c7E66d4bD011D71CCF4Da2C6e055b27dEF0a`](https://robinhoodchain.blockscout.com/address/0x8A35c7E66d4bD011D71CCF4Da2C6e055b27dEF0a) |
| BuybackVault | Robinhood Chain | [`0x5E9eC87b5Ce47B8D07ea95Fcc45c4A878367E9D7`](https://robinhoodchain.blockscout.com/address/0x5E9eC87b5Ce47B8D07ea95Fcc45c4A878367E9D7) |

RouteEscrow and the Receiver implementation have the same address on all three chains, so a route's Receiver does too.
Explorers: [Robinhood Chain](https://robinhoodchain.blockscout.com/address/0x5f400b0e0A3D8Aa6d5f4C89A917b7701729d33ab),
[Arbitrum](https://arbiscan.io/address/0x5f400b0e0A3D8Aa6d5f4C89A917b7701729d33ab),
[Base](https://basescan.org/address/0x5f400b0e0A3D8Aa6d5f4C89A917b7701729d33ab). Deploy blocks and wiring per chain are in
`deployed/<chainId>.json`.

## What each contract does

- **RouteEscrow** holds the payouts of a route that wait: scheduled sends, sweeps and stock buys. Funds move only by an
  EIP-712 order (`"Neroway"`, version 1) that the route's own key signed in the browser. Each order has an index that
  runs once, a `notBefore` and an `expiry`, and a relayer fee paid to whoever submits it. Order kinds: `SEND`,
  `SWAP_STOCK`, `SWEEP` and `RESCUE`.
- **Receiver** is the deposit address of one route, made by CREATE2 from the route id. Anyone can call the escrow's
  `collect`, which pulls what arrived at a route's Receiver into the escrow under that route; a Receiver moves funds
  only when the escrow calls it.
- **StockVenue** buys a stock token for `SWAP_STOCK`: it quotes Uniswap v3 and hookless v4 pools against WETH, ETH and
  USDG and fills through the best one, never below the signed minimum and the price feed's floor.
- **FeedRegistry** maps each stock token to its Chainlink feed. A feed, once set, never changes.
- **BuybackVault** receives 90% of the fees on Robinhood Chain and spends each week's budget in 168 hourly parts on the
  Neroway token, sending every token it buys to `0x000000000000000000000000000000000000dEaD` in the same transaction.

The invariants the tests hold the contracts to are listed in [INVARIANTS.md](INVARIANTS.md).

## Fixed parameters

| Parameter | Value |
| :--- | :--- |
| Largest slippage an order may sign | 10% (`MAX_SLIPPAGE_BPS = 1000`) |
| Oldest price feed answer a stock buy accepts | 26 hours (`SWAP_MAX_AGE`) |
| Gas allowed to quote one pool | 300,000 (`QUOTE_GAS`) |
| Buyback cadence | once an hour, 1/168 of the week's budget |
| Smallest buyback | 0.001 ETH (`MIN_LOT`) |
| Public auction after a silent keeper | 72 hours (`KEEPER_SILENCE`) |

## Build and test

Requires [Foundry](https://book.getfoundry.sh). Libraries are vendored in `lib/`.

```bash
forge build
forge test
```

Fork tests run against the live chains when their RPC is set and skip otherwise:

```bash
FORK_RPC_4663=https://rpc.mainnet.chain.robinhood.com \
FORK_RPC_42161=https://arb1.arbitrum.io/rpc \
FORK_RPC_8453=https://mainnet.base.org \
forge test --match-path 'test/fork/*'
```

Compiler settings of the deployed bytecode: solc 0.8.26, via-IR, optimizer 200 runs, EVM version cancun.

ABIs and a runnable example are in [neroway/interfaces](https://github.com/neroway/interfaces); a check of the live
deployment you can run yourself is in [neroway/verify](https://github.com/neroway/verify).

## License

MIT
