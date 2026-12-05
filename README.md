# Commuto

**Keeps your loan at the cheaper lender, on its own.** A Reactive Network contract watches Morpho's borrow rate and a heartbeat. When Compound v3 has stayed cheaper long enough, counting the effect of your own loan, Commuto moves your whole USDC loan and its collateral there in one transaction, and back again when Morpho is cheaper. You keep custody throughout.

Track: **Set It and Forget It**, Reactive Omni Buildathon. Status: live on Reactive Lasna and Base Sepolia, where it refused, backed off, then moved a real test loan; Base mainnet run with a real loan pending (see [Proof](#proof)).

`forge test`: 81 tests, including the whole loop on a Base mainnet fork through Reactive's own Omni test library.

## Why it exists

Borrow rates on small lending markets spike. On 2026-12-04 the Morpho wstETH/USDC market on Base reached 99% utilization and an 18.4% borrow APR. At the same moment Compound v3 USDC charged about 3% APR. A borrower who is asleep keeps paying the spike.

The fix today is a bot on a server with a hot key that can move your loan. Commuto replaces that bot with a Reactive contract. There is no server and no key. The only caller Commuto accepts is that contract, through Reactive's callback proxy.

Averages are a different story: most of the time the two venues sit close together, and spikes last hours, not weeks. Commuto's value is avoiding spikes, not a steady discount. It holds still unless the other venue stays cheaper for your chosen time.

## Proof

### Live loop on Reactive Lasna -> Base Sepolia, with a real (test) loan

| What | Chain | Address / tx |
|---|---|---|
| CommutoReactive | Lasna 5318007 | [`0x116db7F3C88C5877013C13C6A7Bed499FC524A6a`](https://lasna.reactscan.net/address/0x116db7F3C88C5877013C13C6A7Bed499FC524A6a) |
| Commuto | Base Sepolia 84532 | [`0x3570944D9C03d545aB2C05883777E8Ebd26796Cd`](https://sepolia.basescan.org/address/0x3570944D9C03d545aB2C05883777E8Ebd26796Cd) |
| Loan | Base Sepolia | 5 USDC borrowed on Comet against 0.01 WETH; Morpho WETH/USDC market `0x8de7f457...f434` |

These testnet contracts were deployed during development, before two later safety changes: the LTV cap on the outward leg and the deploy-time checks. Mainnet runs the latest commit.

Every check from setup to the move, in order. Each row is one Reactive callback; heartbeat checks continue after it.

| # | Outcome | Rates (current -> other, loan added) | Base Sepolia tx |
|---|---|---|---|
| 1 | Armed | Comet 1.530% -> Morpho 0.561% | [`0xffc89749...`](https://sepolia.basescan.org/tx/0xffc897495f190ed90e34199b7b527377a259b80772bef6d585aefa296f9e8fc2) |
| 2 | Waiting (30 min hold) | 1.530% -> 0.561% | [`0x2eb5ec86...`](https://sepolia.basescan.org/tx/0x2eb5ec86132a5c5c45827d6368b944367758a333acca5c6f70f57afd78b81ae9) |
| 3 | **Refused**: `DebtAboveCap(5.000006 USDC, cap 1 USDC)` | 1.530% -> 0.560% | [`0x0a549a48...`](https://sepolia.basescan.org/tx/0x0a549a484fab10be7f83086ea1c4812fd4c0f8252dde4561333a3a1d9a7e6656) |
| 4-6 | Cooldown (1 h backoff) | 1.530% -> 0.560% | [`0x0e07b399...`](https://sepolia.basescan.org/tx/0x0e07b399d99a404e441dd8dc0687025ee4dffe43b6f0d317965432512ad99e56) |
| 7 | **Refused** again, debt now 5.000016 USDC | 1.530% -> 0.559% | [`0x560e8f6d...`](https://sepolia.basescan.org/tx/0x560e8f6dc1fa505bebcaa30765fb2a135831c7638e1aae036c282dbe7e3d7090) |
| - | Owner raises the cap to 100 USDC ([`0xbfd6c180...`](https://sepolia.basescan.org/tx/0xbfd6c180c91334c1b5cee003a982d8395787b07a2d6ebd66931c041c2fd0cef4)) | | |
| 8 | Armed | 1.530% -> 0.559% | [`0xa850c20d...`](https://sepolia.basescan.org/tx/0xa850c20d05e02f77f571cbaff1d78cfd26cc5ecc830ad385a0dc2b254974d198) |
| 9 | Waiting | 1.530% -> 0.559% | [`0x83586ea9...`](https://sepolia.basescan.org/tx/0x83586ea92cedf4b62f0777bf16e05783dc3576b28d92811a603f68a1c6ac0efa) |
| 10 | **Moved** to Morpho: debt 5.000024 -> 5.000025 USDC, 0.01 WETH, 420k gas | 1.530% -> 0.558% | [`0x4f65c0da...`](https://sepolia.basescan.org/tx/0x4f65c0da6fe578ab3cdace6b95e43a2f8935fabbf9fa6625c9deae1524fd916c) |
| 11 | Held (now on Morpho, Comet is dearer) | Morpho 0.547% -> Comet 1.530% | [`0xdfbaf348...`](https://sepolia.basescan.org/tx/0xdfbaf348dba19a558c37ef918b07d9b78fefc07afad067124b0090aeb83c2521) |

Check 11 came from the rate trigger: the move's own Morpho accrual woke the Reactive contract once, and Commuto correctly stayed put.

Latency, from the Morpho rate event to Commuto's receipt, both on Base Sepolia's own millisecond clock (`timestampMs`):

| Deployment | Samples (s) |
|---|---|
| Pair 2, busier USDC market `0x8229e714...5182`, RC `0x39d12c72...e37F` (retired) | 0.8, 0.8, 1.4, 1.4, 1.6, 1.6, 1.6 |
| Pair 3, the table above, RC `0x116db7F3...4A6a` | 5.2 (check 11) |

Median 1.5 s, n = 8. Heartbeats cross Lasna's whole-second clock, so we report only the rate path.

A polling keeper is the baseline: [`bench/poller.py`](bench/poller.py) polls a market every 15 s or 60 s and records how long it took to notice each rate change, on the chain's own clock. The mainnet comparison will appear here.

### Base mainnet with a real loan

Pending. This table will list the deploy, the registration, the first `Armed`, the `Moved` transaction and a refusal receipt.

## How it works

```
Base: Morpho AccrueInterest(market)  ─┐
Reactive: Cron1000 heartbeat        ─┤──> CommutoReactive.react()
                                      │      throttles, then requests a callback
                                      v
Base: Callback proxy ──> Commuto.check()      only CommutoReactive, only via the proxy
        quote(): current APR vs the other venue's APR with this loan added
        Held / Armed / Waiting / Cooldown / LowGas  ── receipt only
        Moved   ── Mover: Morpho flash loan -> repay -> withdraw collateral
                    -> supply to the other venue -> borrow there -> repay flash loan
        Refused ── receipt with the reason, then a doubling backoff
```

- **`src/Mover.sol`** moves the whole position between Morpho Blue and Compound v3 in one transaction, using Morpho's fee-free flash loan. It accepts only Morpho markets fixed at deployment. It refuses to merge into existing Comet debt. A move back must land under the owner's LTV cap, read from Morpho's own oracle.
- **`src/Commuto.sol`** is the Base destination, deployed one per owner. It prices the destination with the loan added, so a large loan does not chase a rate its own arrival would erase. A move needs the spread to hold for `minHold` (at least 30 min). Every check emits `Checked`; a failed move emits `Refused(reason)` and backs off 1 h, 2 h ... 32 h; a move is followed by a 6 h lockout.
- **`src/CommutoReactive.sol`** runs on Reactive Network. It subscribes to Cron1000 and to Morpho `AccrueInterest` for one market, and requests `check` with a 1.5M gas limit. The owner can switch either feed off.

## Why Reactive is load-bearing

Take Reactive away and Commuto never runs: `check` accepts only the Reactive contract through the callback proxy (`onlyServiceProvider` + `onlyCallbackSender`). The alternative is a keeper with a hot key holding your Morpho and Comet authorizations. Reactive removes that key and that server.

## Verify it yourself

```bash
git clone --recursive https://github.com/Cassxbt/commuto && cd commuto
BASE_RPC=<Base mainnet RPC with recent archive state> forge test
```

Read the live wiring:

```bash
cast call 0x116db7F3C88C5877013C13C6A7Bed499FC524A6a "destinationChainId()(uint256)" --rpc-url https://lasna-rpc.rnk.dev/
cast call 0x3570944D9C03d545aB2C05883777E8Ebd26796Cd "_CALLBACK_SENDER()(address)" --rpc-url https://sepolia.base.org
cast call 0x3570944D9C03d545aB2C05883777E8Ebd26796Cd "quote()(bool,uint256,uint256,uint256,bool)" --rpc-url https://sepolia.base.org
```

Tests pin the unhappy paths as well as the happy ones:
- a market whose collateral Comet cannot take is refused at deploy;
- an attacker-built Morpho market is refused;
- dust cannot block a move;
- debt is never concentrated onto fewer collaterals;
- a refusal leaves a receipt and backs off;
- a rogue Reactive contract cannot even arm the timer;
- a routine check never emits the Morpho event that would re-trigger it (only a move does, once);
- the requested callback gas covers a real move.

## Real vs simplified

| Piece | State |
|---|---|
| Morpho Blue <-> Compound v3 moves (wstETH and cbETH collateral, USDC debt) | Real contracts, tested on a Base mainnet fork |
| Reactive heartbeat and rate trigger, callback delivery, refusal and move | Live on Lasna -> Base Sepolia |
| Moves on a live mainnet loan | Pending: Base mainnet run |
| Aave v3 | Not a venue yet |
| Positions above ~80% LTV | Cannot move to Comet (borrow factor 0.80). Commuto saves on rates; it is not a liquidation rescue |
| Callback billing | The proxy bills Commuto for every delivered callback, including one it rejects. Fund Commuto with a plain transfer (the deploy script does); the owner can `withdraw` it |
| Scope | One owner, one market, one Commuto per deployment |

## Risks

- **Unaudited and immutable.** Use a wallet that holds only the loan, and keep the loan small.
- **Account-wide approvals.** Morpho `setAuthorization` and Comet `allow` let Commuto act on every position of that wallet, not just this loan. Commuto only ever touches the one market listed at deploy, but the approval itself is broad.
- **LTV cap.** `maxLtv` caps where a move may land, on both venues. It must sit at least 5 points under both Morpho's LLTV and Comet's liquidation factor (0.80 at most for wstETH). Start at 65% LTV or lower.
- **Trigger cost.** Anyone can make Morpho emit `AccrueInterest`, and the Reactive contract pays for every delivered event even when it ignores it. If that happens, `setFeeds(true, false)` keeps only the heartbeat.
- **Callback proxy.** Reactive's Base callback proxy is upgradeable by its owner. The worst it can do is send extra checks and charge Commuto's ETH balance, so keep that balance small.
- **Sampled hold.** The spread is sampled on each check (about every 13 minutes), not watched continuously.
- **Unfunded means stalled.** If Commuto's balance runs out, the proxy records a debt and stops delivering checks. `coverDebt()` after a top-up resumes them.

## Runbook

1. Deploy both contracts: copy `deploy/base-mainnet.env.example` to `.env`, set `COMMUTO_OWNER` to the loan wallet, then `forge script script/Deploy.s.sol --broadcast --slow --account <keystore>`. The script checks the chain ids, the market and the wiring, and funds both contracts.
2. From the loan wallet: `Morpho.setAuthorization(commuto, true)`, `Comet.allow(commuto, true)`, then `Commuto.register(marketId, maxLtv, minSpreadBps, minHold, maxDebt)`.
3. Watch `Checked` events on Commuto; `quote()` shows what it sees.
4. To stop: `Commuto.revoke()`, then `setAuthorization(commuto, false)` and `allow(commuto, false)`, then `withdraw` the ETH. On Reactive, `setFeeds(false, false)` and `withdraw`.

## Layout

```
src/Mover.sol             flash-loan move between Morpho and Comet
src/Commuto.sol           Base destination: quote, timer, receipts, backoff
src/CommutoReactive.sol   Reactive contract: heartbeat and rate trigger
script/Deploy.s.sol       deploys both, in the only order that works, and checks the wiring
deploy/                   settings for Base mainnet and for the testnet run
bench/poller.py           polling-keeper baseline
test/                     fork, edge, unit and end-to-end tests
```

Built by cassxbt for the Reactive Omni Buildathon. MIT licence.
