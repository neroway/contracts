# Invariants

Written before the contract code.

Each line is a sentence a test can check. Contract invariants run in a Foundry handler; APP checks run in the web
app's e2e suite.

## Accounting (AC)
- AC-1 For every token, the escrow's balance is at least the sum of all route balances of that token; equal when no
  one sent the escrow funds directly.
- AC-2 `collect` credits a route exactly the amount the escrow's balance grew by.
- AC-3 `execute` lowers exactly one route's balance of `token` by exactly `amount + relayerFee`.
- AC-4 Only `collect` raises a route balance and only `execute` lowers it.
- AC-5 An order may ask for the whole balance (`amount = max`) only as SWEEP or RESCUE.

## Authorisation (AU)
- AU-1 A route's funds move only by an order whose signer and salt hash to that route id.
- AU-2 Changing any order field after signing makes `execute` revert.
- AU-3 An order signed for one chain or escrow reverts on any other.
- AU-4 Each (route id, index) executes at most once; invalidated indices never execute.

## Time (TM)
- TM-1 No order executes before `notBefore`. TM-2 No order executes after `expiry`.

## Receiver (RC)
- RC-1 `receiverOf` returns the same address before and after deployment.
- RC-2 A Receiver sends funds only to the escrow.
- RC-3 `collect` is permissionless and repeatable; repeated calls never double-credit.
- RC-4 Funds sent to a route's Receiver end up credited to that route, except tokens `collect` refuses, which leave
  the Receiver only by RESCUE.
- RC-5 RESCUE moves only a token `collect` refuses, from the route's own Receiver straight to the signed recipient
  (fee to the submitter); no escrow balance changes and its index is used once.
- RC-6 No order pays the Receiver implementation; SWAP_STOCK and RESCUE also never pay a deployed Receiver of this
  escrow.

## Stocks and oracle (ST)
- ST-1 No call ever increases the escrow's balance of any stock token. The stock set is the registry at call time;
  a token collected before its feed was added stays credited and SEND-able.
- ST-2 After SWAP_STOCK the recipient's `tokenOut` balance grew by at least the effective minimum.
- ST-3 A feed answer that is not positive or older than its max age makes SWAP_STOCK revert.
- ST-4 SWAP_STOCK reverts where no StockVenue is set and when `tokenOut` has no feed.
- ST-5 The venue fills through the candidate with the best quoted output for the actual input; a candidate whose
  quote fails or fills partially is skipped and never blocks the others, except in a locked context, where the swap
  reverts (ST-8).
- ST-6 A swap reads a feed no older than 26 h; with a sequencer feed configured, no swap while the sequencer is down
  or within 1 h of its return.
- ST-7 `maxSlippageBps` is at most 1,000 for every order kind and for the oracle minimum.
- ST-8 The venue never chooses a pool in a locked context: when the PoolManager is unlocked, or an initialised v3
  candidate is locked, the whole swap reverts and the order stays unused.
- ST-9 Each candidate costs at most `QUOTE_GAS` (300,000) to quote, and a candidate whose spot price is already past
  the order's price limit is not quoted.

## Feed registry (FR)
- FR-1 A feed once set never changes. FR-2 Only the owner adds feeds, and only for tokens without one.

## Buyback (BB)
- BB-1 ETH leaves the vault only as the input of a keeper swap, or as an auction lot paid to a taker against project
  tokens delivered to the dead address in the same call.
- BB-2 After every `buyback` the vault holds zero project tokens; `Burned` reports the amount bought and the amount
  burned apart; auction tokens go from the taker straight to the dead address and the vault never holds them.
- BB-3 Per epoch the vault spends at most the epoch budget: the balance at the epoch's first spend when it is at
  least `MIN_BUDGET` (168 × `MIN_LOT`), otherwise none until it is. Per call or slot at most budget / 168, and no
  chunk or lot under `MIN_LOT`.
- BB-4 Token and pool are set once. BB-5 Only the keeper buys through the pool. After 72 h without a keeper call that
  did not revert, and once a keeper fill has set a reference, the public path is the auction; owner configuration
  (`setKeeper`) is not keeper activity.
- BB-6 Every keeper call that does not revert records liveness; a keeper call that is too soon or whose chunk is
  under `MIN_LOT` moves no ETH and no tokens, and does not revert for it.
- BB-7 The auction reads no pool. Each hourly slot fills at most once, for `lot × ref × m` project tokens (`m`
  falling linearly from 2.0 to 0.5 over the slot, rounded up), with `lot = min(balance, budget / 168,
  budget − spent)` and no lot under `MIN_LOT`, bounded by the taker's `maxTokens` and `minLot`. A keeper fill sets
  `ref` to its own rate; an auction fill sets `ref` to the paid rate held between 0.99 × `ref` and 2 × `ref` (both
  rounded up). Each slot that ends unfilled while the auction is open and that offered a lot of at least `MIN_LOT`
  lowers `ref` by 1 %; a slot with no lot never moves it. `ref` never reaches 0.
- BB-8 The buyback pool is hookless with a fee of at most 1 %.
- BB-9 Which slots offered a lot is judged from the balance recorded at the last checkpoint. `receive`, `take`,
  `buyback` and `checkpoint()` apply the steps owed before they record the balance, and `auction()` reports the
  reference a checkpoint would store. ETH that reaches the vault without a call counts for stepping only from the
  next checkpoint.

## Hostile tokens and reentrancy (HT)
- HT-1 A fee-on-transfer token is credited by the received delta. HT-2 A token returning false is handled.
- HT-3 A reentrant call from a token or recipient hook cannot execute the same order twice or spend beyond balance.

## Relayer (RL)
- RL-1 `msg.sender` receives exactly the signed `relayerFee`. RL-2 Any failed interaction reverts the whole call.

## App checks (APP)
- APP-1 No request leaving the browser contains seed, spend key, view key or route signer key (request interception).
- APP-2 The page's CSP blocks every third-party script.
- APP-3 The proxy writes no request body, IP or order id to disk or logs.
- APP-4 Leg B is never created before the W1 and W2 confirmation thresholds.
- APP-5 A deposit address is used only when the second proxy host (or a key-free provider read) returns the same one.
- APP-6 Restoring the seed reproduces every route key (published test vectors).
- APP-7 With "split" chosen, the planner never emits a single output within 1% of input minus fees.

## Test plan
- Unit tests per function and per named revert; handler with ghost balances per route, weighted actions (collect,
  execute each kind, invalidate, direct transfers, warp, feed updates, hostile token).
- Deterministic deep run of several thousand actions; assert executed, swept, failed-and-retried counts above zero.
- Mutation checks: remove the bitmap set, drop the domain chain id, use `>=` for expiry, skip the
  oracle minimum, credit `amount` instead of delta, let the vault keep bought tokens. Each must fail a test.
- Fork tests on 4663: real ETH/USD, USDG/USD and equity feeds; NVDA and at least four other stock swaps through real
  v3 and v4 pools; a recipient that refuses the token reverts cleanly. Forks of 42161 and 8453 for SEND and collect.
- Adversarial review given only the contracts and this file; every finding became a regression test in `test/adversarial*`.
