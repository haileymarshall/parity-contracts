# Parity contracts

Fixed rates for Tydro (an Aave v3.x market) on Ink. Fix what a loan costs, fix what a deposit earns, or cap what a loan
can cost. Live on Ink mainnet since 31 December 2026; positions open from
8 January 2027.

| Contract | Job |
| :-- | :-- |
| `RateOracle` | Reads Tydro's interest indexes. Keeps a windowed average, a slow average and a fixed reading for every 00:00 UTC. No owner |
| `ParityBook` | One per market. Prices, opens, closes and settles positions (ERC-721), and counts what is owed |
| `ParityVault` | One per market. Holds all the money and supplies it to Tydro. Its depositors take the other side of every position |
| `ParityOrders` | Limit orders with money in escrow. No owner |
| `ParityTimelock` | Owns the settings. A change waits 48 hours, which can never be shortened, and at most 30 days. It is void three days later |
| `ParityToken`, `BurnAuction` | Fixed supply token; protocol fees leave only when someone burns it for them, never for less than 1,000 |
| `PositionRenderer` | On-chain image for a position, and a list of what someone holds |
| `testnet/` | Stand-in for Tydro and free test tokens. Never deployed on mainnet |

## Addresses on Ink (chain 57073)

| Contract | Address |
| :-- | :-- |
| `RateOracle` | `0xb5F86d102AED77695F75c75Ae9130bB378C9c24c` |
| `ParityBook` (USDC) | `0x11376B6B55f87753dA193ed61A3FaF596bA96a2d` |
| `ParityVault` (USDC) | `0x4e498D00ebB35923f76bD4cEd327b0006319EAf7` |
| `ParityOrders` | `0xfe1f97542BE20b8D7d4fBb974FC7caffD935C9Ad` |
| `ParityTimelock` | `0x62b501859be1234f0dD41E92a355Dd5e659C36Df` |
| `ParityToken` | `0xb6e1A155E62577Fc4655A0bBcb1986ee040cA11f` |
| `BurnAuction` | `0xcF933D8817257b112bc02D8d8C8Db0023558EB3B` |
| `PositionRenderer` | `0x512ff37eDB7f00a448E7e9e0d1b687AeA097AA38` |

An earlier oracle at `0x67613B2430A8DDF76E674CE3A17E7Bb170B4dcDC` is not used by anything.

## How a position works

- **LOCK** pays `notional * (borrowIndex(end) / borrowIndex(start) - 1)`. The buyer pays a fixed amount now.
- **CAP** pays the part of the same amount that is above a strike. Five strikes.
- **EARN** takes a deposit and pays it back with an exact amount of interest.

Everything is paid in full at the start. The vault sets aside the largest possible payout. Positions end at a 00:00 UTC and
settle on that midnight's index, whoever settles and however late. Growth of the index above a fixed yearly rate, `ceiling`
(20% on mainnet), does not count, so what a position is owed never passes what was set aside for it. The limit is applied day by
day, from one recorded midnight to the next, so nobody can change a payout by choosing when to call something.

If nobody records a midnight within six hours of it, its index is set cautiously: never above what the rate before the silence
would have given. Recording it is one call to `poke`. For positions that go on, days nobody recorded count as if the rate had been
the same on each of them.

After months without a call, bring the oracle up to date with `catchUp` and the book with `rollTo`, in as many parts as needed.
Doing it in parts gives every day the same index as doing it at once.

## What must always hold

1. `vault.grossAssets() >= book.reserved()`, give or take a few units of aToken rounding.
2. `reserved` is exactly the sum of `maxPayout + fee` over open positions, and returns to zero when all have ended.
3. Nobody can stop a holder closing or settling, or a depositor withdrawing money that backs nothing, down to `exitUtil`:
   those who stay never end up with positions using more than that share of their money (50% on mainnet). One address the token
   refuses to pay never blocks anyone else (`owed`, `payOwed`).
4. No setting changes the value of a position that is already open.
5. Opening and closing at once never makes money. Closing early never pays for a rise in rates that has not accrued.
6. The governor (a 48 hour timelock) cannot take money out, only change prices for new positions inside hard limits, the
   guardian and the fee sink.
7. Positions are priced and limited only on money that has been in the vault for several days (3.5 to 7 on mainnet) and is not
   waiting to leave. A visit of a day or two never makes a position cheaper or possible.
8. Whoever leaves with money that had been here for days when they asked takes their exact part of gains still being shared out.
   A withdrawal that was not taken in time can be renewed with `requestWithdraw(0)`, which keeps that part.

## Known and accepted

- **Someone rich can hold Tydro's rate up for a long time.** The oracle limits what a push of hours can do. A push held until
  maturity really is what Tydro charged, so it is paid. `maxLock`, `maxCap` and `maxDeposit` are set far below the cash idle in
  Tydro's market, so that holding it costs more than it pays.
- **Tydro's admins set its rates.** On 30 December 2026 USDC cost a flat 6.30% however much was borrowed, so nobody else can move
  it. When they do, it moves in one step, and prices here only look back: whoever hears first can buy at the old price, up to
  `maxLock` and `maxCap`. The guardian watches Tydro's rate settings and pauses new positions when they change.
- **When rates fall, depositors can take out less for a while.** Positions can then still cost them more than on the first day,
  and those who stay must never carry more than `exitUtil`.
- **The governor is trusted to set sensible prices** for new positions, 48 hours ahead and in public.
- **Tydro is trusted.** A loss there is a loss here. When it has no cash, payouts are made in its aToken.
- **The token issuers are trusted.** If one blocks the vault itself, its money is stuck.
- **Fee-on-transfer and rebasing assets are not supported.** Mainnet uses USDC only.
- **Depositors can keep part of their money ready to leave** by asking again and again from several addresses. They still
  carry every loss up to the second they claim, losses build up slowly, and money that is waiting does not count when new
  positions are priced or limited.
- **Asking to leave can raise the price of new positions**, and staying after all does not undo that for some days. Buyers are
  protected by the limits they set, depositors who stay by the higher price.
- **An order waits while Tydro's rate is over 5% worse for its maker than its averages**, so that whoever fills it cannot push it.
  Within that, it fills at any rate its maker said they would accept.
- **An ended position that nobody settled keeps its largest payout out of reach** of withdrawals, though it no longer counts as risk.
  Anyone can settle it.
- **The governor can point fees somewhere else**, those of open fixed deposits included, and set sizes up to four times the vault's
  cap. A guardian can pause again right after a pause is lifted, until the governor replaces them.
- **A newcomer's shares are worth slightly less than they paid for up to a week** when a gain from an early close is still
  being shared out. They get it back as that gain arrives.
- **A pause needs 48 hours to lift**, because only the governor can. Closing, settling and withdrawing go on meanwhile.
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
