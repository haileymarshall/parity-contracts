# Parity contracts

Fixed rates for one Morpho market on Robinhood Chain (chain 4663): USDG lent against USDe. Fix what a loan costs, fix what a
deposit earns, or cap what a loan can cost. Not deployed yet.

| Contract | Job |
| :-- | :-- |
| `MorphoPool` | The Morpho market behind an Aave-shaped interface, and a receipt for money in it that can be passed on. No owner |
| `RateOracle` | Reads Morpho's interest indexes. Keeps a windowed average, a slow average and a fixed reading for every 00:00 UTC. No owner |
| `ParityBook` | One per market. Prices, opens, closes and settles positions (ERC-721), and counts what is owed |
| `ParityVault` | One per market. Holds all the money and supplies it to Morpho. Its depositors take the other side of every position |
| `ParityOrders` | Limit orders with money in escrow. No owner |
| `ParityTimelock` | Owns the settings. A change waits 48 hours, which can never be shortened, and at most 30 days. It is void three days later |
| `BurnAuction` | Protocol fees leave only when someone burns PARITY for them, never for less than 1,000. The token is launched on its own; the auction takes any plain one and sends it to an address nobody can use |
| `PositionRenderer` | On-chain image for a position, and a list of what someone holds |
| `testnet/` | Stand-in for Morpho and free test tokens. Never deployed on mainnet |

## On Robinhood Chain (4663), since 2 January 2027

Source published on Sourcify. Positions open on 10 January 2027, 00:00 UTC. Some of these addresses are other contracts of ours on Ink,
because the same wallet launched both.

| Contract | Address |
| :-- | :-- |
| `ParityBook` (positions) | `0xb6e1A155E62577Fc4655A0bBcb1986ee040cA11f` |
| `ParityVault` (deposits) | `0x0c66d77cE2b6aa9968442E992b9903C972c57475` |
| `ParityOrders` | `0xcF933D8817257b112bc02D8d8C8Db0023558EB3B` |
| `RateOracle` | `0x8e382F1a78Fa7e51CceA62D00d61DA10379EC4D9` |
| `MorphoPool` | `0x67613B2430A8DDF76E674CE3A17E7Bb170B4dcDC` |
| `ParityTimelock` | `0x8665a1A0f2D499A8200e1aF403595da395E75eB1` |
| `PositionRenderer` | `0x62b501859be1234f0dD41E92a355Dd5e659C36Df` |
| Safe, 2 of 3: proposes changes, gets the protocol's fees until the token is there | `0xBB287d216C9fDF9b1b32b210b957ff8131ae78C2` |
| Guardian, can only pause new positions | `0xc7c6Cb102F1D5B7932D87493729aCD1c71Ea6822` |

## What changed from the version audited on Ink

The Ink version followed Tydro, an Aave v3 market, and was audited four times. This one differs only here:

- `MorphoPool` is new. It holds the Morpho position, counts each depositor's shares, and works out interest up to this second with
  the same sums as Morpho.
- `RateOracle.current` never returns less than the last reading. Aave's indexes only grow. Morpho's supply index falls when it
  writes off a loan, rounding can take a hair off the borrow index, and that one starts again from one when every loan is paid
  back. A fall counts as standing still. The supply rate is measured again from the first `poke` after it. The borrow index, which
  decides payouts, waits until Morpho's has passed its old height, and nothing opens until then.
- Nothing opens in a second in which someone already used the Morpho market, and prices also look at the last hour or two. Morpho
  lends its cash for the length of one call for free, which would otherwise let a buyer hide a jump of the rate.
- Payouts give what there is and keep the rest owed. Only the one who is paid can choose a deposit in Morpho instead of USDG.
- Depositors leave a tenth of what belongs to positions behind them (`COVER`), and nothing opens without it.
- A pause stands for at least 48 hours.
- The token is no longer part of this. `BurnAuction` is given its address, and burns by sending to `0x…dEaD`. The token comes after the
  launch: until then the protocol's half of the fees goes to the multisig that proposes changes. Then the timelock points it at the auction.
- `DeployMainnet.s.sol`: the market, its settings, and a check that the pool's code is ours.
- Names and comments. The rest of `ParityBook`, `ParityVault` and `ParityOrders` is the same.

The fifth audit looked at this version and found 3 medium, 5 low and 4 info issues. All are fixed or listed below, with tests in
`test/audit/`: `FifthMorpho`, `HeldPayout` and `PaceCast`. The sixth checked those fixes and found 2 high, 1 medium, 2 low and 3 info
issues, both high ones in a part the fifth had led to, which is gone again. Tests: `SixthMorpho`. Our own random
tests then found that a lock sold for almost all it can pay was counted as up to 0.06% of its size more than that; such a lock is no
longer sold. The seventh found 2 medium, 4 low and 1 info issue, in and around those fixes. The deposit cap is a plain one again, fixed
deposits start with a lower limit, and the rest is fixed or listed below. Tests: `SeventhMorpho`. These last changes have not been
audited.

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

After months without a call, bring the oracle up to date with `catchUp` and the book with `rollTo`, in as many parts as needed. A part
of 300 days takes about 7M gas.
Doing it in parts gives every day the same index as doing it at once.

## What must always hold

1. `vault.grossAssets() >= book.reserved()`, give or take a few units of rounding.
2. `reserved` is exactly the sum of `maxPayout + fee` over open positions, and returns to zero when all have ended.
3. Nobody can stop a holder closing or settling, or a depositor withdrawing money that backs nothing, down to `exitUtil`
   and `COVER`: those who stay never end up with positions using more than that share of their money (50% on mainnet), nor with less
   than a tenth of what belongs to positions. One address the token refuses to pay never blocks anyone else (`owed`, `payOwed`).
4. No setting changes the value of a position that is already open.
5. Opening and closing at once never makes money. Closing early never pays for a rise in rates that has not accrued.
6. The governor (a 48 hour timelock) cannot take money out, only change prices for new positions inside hard limits, the
   guardian and the fee sink.
7. Positions are priced and limited only on money that has been in the vault for several days (3.5 to 7 on mainnet) and is not
   waiting to leave. A visit of a day or two never makes a position cheaper or possible.
8. Whoever leaves with money that had been here for days when they asked takes their exact part of gains still being shared out.
   A withdrawal that was not taken in time can be renewed with `requestWithdraw(0)`, which keeps that part.

## Known and accepted

- **Someone rich can hold Morpho's rate up for a long time.** Whoever borrows or withdraws the idle cash (39.7M on 31 December 2026)
  makes loans four times dearer, and more by the day. The oracle limits what a push of hours can do. A push held until maturity
  really is what Morpho charged, so it is paid. `maxLock`, `maxCap` and `maxDeposit` are set far below that idle cash, so that
  holding it costs more than it pays.
- **One lender supplies 99.9% of the market** (31 December 2026, one address, a vault that many people pay into). If it takes its idle
  cash out, the rate jumps, at no cost to it, and whoever runs it knows first. The size limits are what bounds the damage: the most
  that all locks and caps together can ever pay is set aside from depositors' money, and at most 40% of that money is at risk.
- **Morpho can write off loans.** If USDe falls faster than loans against it can be closed, everyone who lent shares the loss, the
  vault included. Depositors carry it first. If it is larger than what they own, positions are paid from what is left, first come,
  first served, and the rest stays owed. Nobody can deposit then until positions are covered again. The keeper pauses new positions
  when it sees one, if it has the guardian's key.
- **A depositor whose withdrawal is ready can leave just before a write-off.** A loan under water can be seen beforehand, and whoever
  closes it picks the moment. Those who stay then carry the whole loss. `COVER` keeps them from being left with too little.
- **If every loan is ever paid back, this market is over for Parity.** Morpho then starts its borrow index again from one, and while
  nothing is borrowed anyone can push it far lower for nothing, so it may never pass its old height again. Locks and caps that are open
  keep what had built up by then and get nothing for the rest of their term, and nothing new opens. Closing, settling and withdrawing
  go on. It takes all 350M being paid back. The way on is a new deployment.
- **About one second in twenty nothing can open**, because someone else used the market in it, and only one position or order can open a
  second, because opening one uses it too. Someone who pays for a transaction every
  second can keep new positions from opening. Closing, settling and withdrawing never wait.
- **For the first hour or so after a jump of Morpho's rate**, someone with millions of their own, not borrowed for one call, can push it
  back for a second and open at the averages from before. The size limits bound that.
- **"The rate now" is the average since Morpho last counted interest**, which is usually less than a minute ago. In a market nobody uses
  it would lag behind a rate that climbs by itself.
- **Morpho's owner can take up to a quarter of the interest that lenders earn.** Today it takes nothing. It can change nothing else here.
- **Rewards that others hand out for lending on Morpho** go to `MorphoPool` and cannot be collected.
- **When rates fall, depositors can take out less for a while.** Positions can then still cost them more than on the first day,
  and those who stay must never carry more than `exitUtil`.
- **The governor is trusted to set sensible prices** for new positions, 48 hours ahead and in public.
- **Morpho, its rate model, and the price feed of its market are trusted.** When Morpho has no cash, a payout waits in the vault
  until there is some. Whoever is owed can call `payOwed` to take `MorphoPool` receipts at once, which turn into USDG there later.
- **Anyone can lend to Morpho on `MorphoPool`'s behalf.** That money belongs to nobody and cannot be taken out. Morpho then holds more
  for the pool than `totalShares` says, never less.
- **The token issuers are trusted.** If one blocks the vault itself, its money is stuck.
- **Fee-on-transfer and rebasing assets are not supported.** Mainnet uses USDG only.
- **Depositors can keep part of their money ready to leave** by asking again and again from several addresses. They still
  carry every loss up to the second they claim, losses from rates build up slowly, and money that is waiting does not count when new
  positions are priced or limited.
- **Someone with as much money as the vault's cap can hold all of it** (250,000 at launch), for what it costs to leave that money here, by
  asking to leave and not going, or by going and coming back. That money backs nothing, so nothing opens and nobody else can deposit
  meanwhile. Nobody loses anything. Any cap can be filled like this, and rules against it only raised the amount it takes and let the
  vault grow past its cap. The way on is a new deployment with a higher one.
- **Fixed deposits can keep depositors from leaving.** When one opens, all of them together are at most twice the money that backs them.
  After that depositors leave first come, first served, and what `COVER` keeps, a tenth of all fixed deposits, falls on those who are
  left, for up to 180 days. `maxDeposit` is 100,000 at launch, so that is about 10,000 in all. It should only go up as the vault grows.
- **Asking to leave can raise the price of new positions**, and staying after all does not undo that for some days. Buyers are
  protected by the limits they set, depositors who stay by the higher price.
- **An order waits while Morpho's rate is over 5% worse for its maker than its averages**, so that whoever fills it cannot push it.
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
forge test   # unit, attack and random-action tests. test/morpho runs Morpho's own bytecode
ROBINHOOD_RPC=https://rpc.mainnet.chain.robinhood.com forge test --mc ForkTest   # against the real Morpho, launch script included
```

Mainnet settings are in `script/DeployMainnet.s.sol`.
