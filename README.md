# Parity contracts

Fixed rates for Tydro (an Aave v3.x market) on Ink. Fix what a loan costs, fix what a deposit earns, or cap what a loan
can cost. Not deployed on mainnet yet.

| Contract | Job |
| :-- | :-- |
| `RateOracle` | Reads Tydro's interest indexes. Keeps a windowed average, a slow average and a fixed reading for every 00:00 UTC. No owner |
| `ParityBook` | One per market. Prices, opens, closes and settles positions (ERC-721), and counts what is owed |
| `ParityVault` | One per market. Holds all the money and supplies it to Tydro. Its depositors take the other side of every position |
| `ParityOrders` | Limit orders with money in escrow. No owner |
| `ParityToken`, `BurnAuction` | Fixed supply token; protocol fees leave only when someone burns it for them |
| `PositionRenderer` | On-chain image for a position |
| `testnet/` | Stand-in for Tydro and free test tokens. Never deployed on mainnet |

## How a position works

- **LOCK** pays `notional * (borrowIndex(end) / borrowIndex(start) - 1)`, up to a ceiling. The buyer pays a fixed amount now.
- **CAP** pays the part of the same amount that is above a strike, up to a ceiling. Five strikes.
- **EARN** takes a deposit and pays it back with an exact amount of interest.

Everything is paid in full at the start. The vault sets aside the largest possible payout. Positions end at a 00:00 UTC and
settle on that midnight's index, whoever settles and however late.

## What must always hold

1. `vault.grossAssets() >= book.reserved()`, give or take a few units of aToken rounding.
2. `reserved` is exactly the sum of `maxPayout + fee` over open positions, and returns to zero when all have ended.
3. Nobody can stop a holder closing or settling, or a depositor withdrawing money that backs nothing. One address the token
   refuses to pay never blocks anyone else (`owed`, `payOwed`).
4. No setting changes the value of a position that is already open.
5. Opening and closing at once never makes money. Closing early never pays for a rise in rates that has not accrued.
6. The governor (a 48 hour timelock) cannot take money out, only change prices for new positions inside hard limits, the
   guardian and the fee sink.

## Known and accepted

- **Someone rich can hold Tydro's rate up for a long time.** The oracle limits what a push of hours can do. A push held until
  maturity really is what Tydro charged, so it is paid. `maxLock`, `maxCap` and `maxDeposit` are set far below the cash idle in
  Tydro's market, so that holding it costs more than it pays.
- **The governor is trusted to set sensible prices** for new positions, 48 hours ahead and in public.
- **Tydro is trusted.** A loss there is a loss here. When it has no cash, payouts are made in its aToken.
- **The token issuers are trusted.** If one blocks the vault itself, its money is stuck.
- **Fee-on-transfer and rebasing assets are not supported.** Mainnet uses USDC only.
- **Capacity can be filled** by anyone who pays for positions. Each kind has its own limit, so one never blocks the others.
- Liabilities inside one strike are netted over positions opened on different days, so the share price can be slightly high
  until they settle. This never affects whether payouts are covered.

## Run it

```bash
git submodule update --init
forge test                                                         # unit, attack and random-action tests
INK_RPC=https://rpc-gel.inkonchain.com forge test --mc ForkTest    # against the real Tydro, launch script included
```

Mainnet settings are in `script/DeployMainnet.s.sol`.
