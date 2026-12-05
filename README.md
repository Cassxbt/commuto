# Commuto

**Keeps your USDC loan at the cheaper lender, on its own.** When Morpho's borrow rate spikes above Compound v3's and stays there, Commuto moves your whole loan and its collateral in one transaction, and back again when Morpho is cheaper. You keep custody throughout.

> No bot, no server, no hot key. While you are away, a Reactive contract is the only thing that can make Commuto act.

| | |
|---|---|
| Track | **Set It and Forget It**, Reactive Omni Buildathon |
| Reactive contract | [`0x4E8336D49e3A988C5F9ECC3F2bC05E814238F087`](https://lasna.reactscan.net/address/0x4E8336D49e3A988C5F9ECC3F2bC05E814238F087) on Reactive Lasna (5318007) |
| Commuto | [`0xbDCaa73A0F346Bc1727F2cF519a7f390DcD39c86`](https://sepolia.basescan.org/address/0xbDCaa73A0F346Bc1727F2cF519a7f390DcD39c86) on Base Sepolia (84532) |
| A move | [`Moved` Morpho -> Compound](https://sepolia.basescan.org/tx/0x81e41fda6dcb3f9d14266c1c3710e44173ffae724d086ddd626c88f1fdd28371) after a rate spike: 5.000064 USDC, 0.01 WETH, 491k gas |
| A refusal | [`Refused: DebtAboveCap`](https://sepolia.basescan.org/tx/0x0a549a484fab10be7f83086ea1c4812fd4c0f8252dde4561333a3a1d9a7e6656) (pair 3, retired), then a doubling backoff |
| Source | Exact match on Sourcify: [Commuto](https://repo.sourcify.dev/84532/0xbDCaa73A0F346Bc1727F2cF519a7f390DcD39c86), [Reactive contract](https://repo.sourcify.dev/5318007/0x4E8336D49e3A988C5F9ECC3F2bC05E814238F087) |
| Judge console | [cassxbt.github.io/commuto](https://cassxbt.github.io/commuto/): live state, every claim re-checked in your browser, and seven attacks you can fire |
| Verify, no wallet | `node scripts/verify.mjs` re-reads every row of this README from both chains |
| Demo video | (link added at submission) |

> **What is live, stated up front.** Everything here runs on testnets: Reactive Lasna and Base Sepolia, with real Morpho Blue and Compound v3 contracts and a real (test) loan of 5 USDC against 0.01 WETH. The same contracts are tested against Base mainnet Morpho and Compound on a fork. Nothing has run on mainnet. The code is unaudited.

## Why it exists

Borrow rates on small lending markets spike. On 2026-12-04 the Morpho wstETH/USDC market on Base reached 99% utilization and an 18.4% borrow APR, while Compound v3 USDC charged about 3%. A borrower who is asleep keeps paying the spike.

The fix today is a keeper bot on a server, holding a hot key with full Morpho and Compound approvals over your account. Commuto replaces the bot with a Reactive contract. There is no server to run and no key to steal.

Most of the time the two lenders sit close together; spikes last hours, not weeks. Commuto's value is avoiding spikes, not a steady discount, so it holds still unless the other lender stays cheaper for your chosen time.

## Why Reactive is load-bearing

Without Reactive there is nothing watching while you sleep. `Commuto.check` accepts exactly one caller: Reactive's callback proxy, delivering for exactly one Reactive contract (`onlyServiceProvider` + `onlyCallbackSender`). The owner can run the same gated check by hand with `poke()`, as a manual fallback; nothing else can make Commuto act. The Reactive contract is the watcher: it subscribes to Morpho's `AccrueInterest` for one market on Base Sepolia and to Reactive's own Cron1000 heartbeat, and it decides when a check is worth paying for.

```mermaid
flowchart LR
  subgraph base1 [Base Sepolia · 84532]
    M[Morpho AccrueInterest<br/>one market]
  end
  subgraph lasna [Reactive Lasna · 5318007]
    C[Cron1000 heartbeat]
    R[CommutoReactive.react<br/>rate step + throttle]
  end
  subgraph base2 [Base Sepolia · 84532]
    P[Callback proxy]
    K[Commuto.check<br/>quote, hold, gates]
    X[Mover: Morpho flash loan<br/>repay, withdraw, supply, borrow]
  end
  M --> R
  C --> R
  R -- requestCallback --> P
  P --> K
  K -- every gate passed --> X
  K -- otherwise --> E[Checked / Refused receipt]
```

## The gates

A move happens only if every gate passes. Each check leaves a `Checked` receipt; a failed move leaves `Refused(reason)`.

0. **Only Reactive.** The call comes through the callback proxy, for the one Reactive contract pinned at deploy. The owner's manual `poke()` runs the same gates.
1. **Authorized.** The owner still has Commuto approved on Morpho and Compound.
2. **Debt cap.** The exact debt, after accrual, is at or under the owner's `maxDebt`.
3. **Pays after impact.** The other lender's rate is quoted with this loan added, and must beat the current rate by `minSpreadBps`.
4. **Held.** That spread has held for `minHold` (at least 30 minutes), measured in timestamps.
5. **Not too soon.** A move is followed by a 6-hour lockout; refusals back off 1 h, 2 h ... 32 h.
6. **Still pays.** After Morpho accrues, Commuto quotes again. If the spread closed, it refuses with `SpreadGone` and disarms.
7. **Lands safely.** The position's LTV must be under the owner's `maxLtv` on the destination lender; when landing on Compound, it takes the higher of Morpho's oracle and Compound's own feeds.
8. **Known market.** Only the Morpho market fixed at deploy, and only collateral Compound accepts.

## Evidence

Every row below is checked by `node scripts/verify.mjs`: the Lasna request must carry a `CheckRequested` from the Reactive contract with the stated trigger, a rate-triggered row's origin must be a Morpho `AccrueInterest`, and the Base Sepolia callback must come through the callback proxy with the stated outcome.

### Pair 4: the current code

The loan starts on Morpho, which is cheap. A second test wallet borrows 130 USDC, pushing Morpho's utilization to 98.7% and its rate to 3.42%, against Compound's 1.53%.

<!-- EVIDENCE:BEGIN reactive=0x4E8336D49e3A988C5F9ECC3F2bC05E814238F087 commuto=0xbDCaa73A0F346Bc1727F2cF519a7f390DcD39c86 -->
| # | What happened | Origin (Base Sepolia) | Request (Lasna) | Callback (Base Sepolia) |
|---|---|---|---|---|
| D | Deploy and wire: Reactive contract, Commuto, funding, `setTarget` | | [`0xac9b5192`](https://lasna.reactscan.net/tx/0xac9b5192d892a8a2577026d47bf12099f59cb8d9db304e558dab54acee901856) [`0xcb57c6a7`](https://lasna.reactscan.net/tx/0xcb57c6a70b6c29b8b3bf532b7a7988690d1b3ef87e5af19375b283f9a7d55e66) | [`0xb5b55a38`](https://sepolia.basescan.org/tx/0xb5b55a382325ea9112edd6c357a55ed3793e4fc544404d3ec786ee67c8e420df) [`0x1a29a6e0`](https://sepolia.basescan.org/tx/0x1a29a6e0f4f4af14a31e7697129b59b677533771ad4f5e020607f29d02e262f4) |
| S | The spike: another wallet borrows 130 USDC | | | [`0x642c1e5f`](https://sepolia.basescan.org/tx/0x642c1e5f770686d8893ca6437bc50a3a752410d8727b590ec69d94265b5d04ea) |
| 1 | `Armed` by the rate trigger, 1.2 s after the spike: Morpho 3.42% vs Compound 1.53% | [`0x642c1e5f`](https://sepolia.basescan.org/tx/0x642c1e5f770686d8893ca6437bc50a3a752410d8727b590ec69d94265b5d04ea) | [`0x2253ea5e`](https://lasna.reactscan.net/tx/0x2253ea5e9cf26c88a51737d82dd5624baa35c9e4fb752db65bd3a98e393a809f) | [`0x634f6689`](https://sepolia.basescan.org/tx/0x634f66894b2b5932a3af772dd7ce5af43be5a0c922b0efc3a229eb39b3ff93bb) |
| 2 | `Waiting` on the heartbeat: the 30-minute hold has not passed | | [`0x8c757333`](https://lasna.reactscan.net/tx/0x8c757333f98502cca4633830c60ab2bcc64cdcb0fd0ab546e2162d8c8b59d4c9) | [`0xb4665711`](https://sepolia.basescan.org/tx/0xb4665711dd725f221174427794ba03427b238d469629f9b8f54ed39679433564) |
| R | The owner raises the debt cap to 100 USDC; registering again restarts the hold | | | [`0x84bfd403`](https://sepolia.basescan.org/tx/0x84bfd4033c9f999e064cf73820fb06524720d8695ef00d7764d28b9853308aa0) |
| 3 | `Armed` again by the rate trigger, 2.2 s after a public `accrueInterest` call | [`0x8660aca9`](https://sepolia.basescan.org/tx/0x8660aca9b6b66f78070980aeeba4748b295cdf1bf7baebc988f7209e063c9f7b) | [`0x53ce853b`](https://lasna.reactscan.net/tx/0x53ce853bddbb30a0e997ab5e2869cf1c5835288b8aeb0b04cbf5b3ee933daae9) | [`0x7774cad0`](https://sepolia.basescan.org/tx/0x7774cad018f567e83ab073749a8a90586f1025fda951c79d1b00138a2e3a9ffc) |
| 4 | `Moved` to Compound on the heartbeat: 5.000064 USDC and 0.01 WETH, 491k gas (3.434% -> 1.532%) | | [`0x90176550`](https://lasna.reactscan.net/tx/0x901765505eb5ffbc82b1f19674a97def5607c86a82879cc109de6c9ae6b74f9b) | [`0x81e41fda`](https://sepolia.basescan.org/tx/0x81e41fda6dcb3f9d14266c1c3710e44173ffae724d086ddd626c88f1fdd28371) |
| 5 | `Held` by the rate trigger, woken by the move's own accrual (5.2 s): now on Compound at 1.532% vs Morpho 3.435% | [`0x81e41fda`](https://sepolia.basescan.org/tx/0x81e41fda6dcb3f9d14266c1c3710e44173ffae724d086ddd626c88f1fdd28371) | [`0x96d48ffe`](https://lasna.reactscan.net/tx/0x96d48ffe0f3aad45a83bd8281cd49cfda4c9a09546c5f3be201554b8aef88d80) | [`0xa2e1ae34`](https://sepolia.basescan.org/tx/0xa2e1ae34f9148b0f2b1b9d275005874a249e5b01b08f5615c5195e6a5e741547) |
<!-- EVIDENCE:END -->

### Pair 3: the full loop on earlier code (retired)

Deployed before three later safety changes (the LTV cap on the outward leg, Compound's own prices in that cap, and the re-quote after accrual), then retired: feeds off, REACT withdrawn, approvals revoked. Its loan started on Compound and moved to Morpho.

<!-- EVIDENCE:BEGIN reactive=0x116db7F3C88C5877013C13C6A7Bed499FC524A6a commuto=0x3570944D9C03d545aB2C05883777E8Ebd26796Cd -->
| # | What happened | Origin (Base Sepolia) | Request (Lasna) | Callback (Base Sepolia) |
|---|---|---|---|---|
| 1 | `Armed` on the heartbeat: Compound 1.530% vs Morpho 0.561% with the loan added | | [`0x7f9bd236`](https://lasna.reactscan.net/tx/0x7f9bd236c76186c93cb1b1d73a07dfbbbd7bc05b239812e846fcf515f35d897c) | [`0xffc89749`](https://sepolia.basescan.org/tx/0xffc897495f190ed90e34199b7b527377a259b80772bef6d585aefa296f9e8fc2) |
| 2 | `Waiting` on the heartbeat (30-minute hold) | | [`0x5504f2cd`](https://lasna.reactscan.net/tx/0x5504f2cd9e2a5d62f3d9b80fca7cb366514ca800816d0bc25cb90eab571bd02e) | [`0x2eb5ec86`](https://sepolia.basescan.org/tx/0x2eb5ec86132a5c5c45827d6368b944367758a333acca5c6f70f57afd78b81ae9) |
| 3 | `Refused` on the heartbeat: DebtAboveCap, 5.000006 USDC over a 1 USDC cap | | [`0x6a773616`](https://lasna.reactscan.net/tx/0x6a77361601a9e5280f170f4ec1e6466bce5257a6a2d3e33d00de8b9654f8db1f) | [`0x0a549a48`](https://sepolia.basescan.org/tx/0x0a549a484fab10be7f83086ea1c4812fd4c0f8252dde4561333a3a1d9a7e6656) |
| 4 | `Cooldown` on the heartbeat (1 h backoff) | | [`0xbd445dd0`](https://lasna.reactscan.net/tx/0xbd445dd09cb1658c722ae224e0ceaa131bc985e9074774ebbfbab604a69e28c8) | [`0x0e07b399`](https://sepolia.basescan.org/tx/0x0e07b399d99a404e441dd8dc0687025ee4dffe43b6f0d317965432512ad99e56) |
| 5 | `Cooldown` on the heartbeat | | [`0xca184991`](https://lasna.reactscan.net/tx/0xca1849911dfac10c3059d1dd18013cb9cc47705c9344e9050727bc51360d2621) | [`0x76e833ec`](https://sepolia.basescan.org/tx/0x76e833ec0dfb2eb7b5ced9302636642aee110abcc8111618365eecf1f078c9b5) |
| 6 | `Cooldown` on the heartbeat | | [`0xa82b8ba7`](https://lasna.reactscan.net/tx/0xa82b8ba7ef0e9e9a7e5cc0d2836ff927ca3a4362276096f5e9133ea919761584) | [`0xe04c3f23`](https://sepolia.basescan.org/tx/0xe04c3f23d4af2226999f4e929f47e9540b399f71101145a45bfddac030e908c0) |
| 7 | `Refused` again on the heartbeat: DebtAboveCap, debt now 5.000016 USDC | | [`0xef485e45`](https://lasna.reactscan.net/tx/0xef485e45ca2690ac0c9f2115fcbec26b5c44462f2f6a4ae71e0788a565ecabf4) | [`0x560e8f6d`](https://sepolia.basescan.org/tx/0x560e8f6dc1fa505bebcaa30765fb2a135831c7638e1aae036c282dbe7e3d7090) |
| R | The owner raises the cap to 100 USDC | | | [`0xbfd6c180`](https://sepolia.basescan.org/tx/0xbfd6c180c91334c1b5cee003a982d8395787b07a2d6ebd66931c041c2fd0cef4) |
| 8 | `Armed` on the heartbeat | | [`0x89c80dc3`](https://lasna.reactscan.net/tx/0x89c80dc3944702cd6d494b421fb9915d56e6971cb202974b406f6dfa7157137f) | [`0xa850c20d`](https://sepolia.basescan.org/tx/0xa850c20d05e02f77f571cbaff1d78cfd26cc5ecc830ad385a0dc2b254974d198) |
| 9 | `Waiting` on the heartbeat | | [`0x2914a5c8`](https://lasna.reactscan.net/tx/0x2914a5c8bf8235bc4e7c406f5793908e30bb040dee9e59eed63cac9f7f88aa93) | [`0x83586ea9`](https://sepolia.basescan.org/tx/0x83586ea92cedf4b62f0777bf16e05783dc3576b28d92811a603f68a1c6ac0efa) |
| 10 | `Moved` to Morpho on the heartbeat: 5.000024 USDC and 0.01 WETH, 420k gas | | [`0x8d9ee8d0`](https://lasna.reactscan.net/tx/0x8d9ee8d0047143c02fbb9d1f0b8c4de048eef45c5b5b998f6c04028fefa833db) | [`0x4f65c0da`](https://sepolia.basescan.org/tx/0x4f65c0da6fe578ab3cdace6b95e43a2f8935fabbf9fa6625c9deae1524fd916c) |
| 11 | `Held` by the rate trigger, woken by the move's own accrual (5.2 s) | [`0x4f65c0da`](https://sepolia.basescan.org/tx/0x4f65c0da6fe578ab3cdace6b95e43a2f8935fabbf9fa6625c9deae1524fd916c) | [`0xf21681f4`](https://lasna.reactscan.net/tx/0xf21681f4dc6b5b73ce43cf144c0cebffcabb01e2c6ddff0251cf83c386fc5a0c) | [`0xdfbaf348`](https://sepolia.basescan.org/tx/0xdfbaf348dba19a558c37ef918b07d9b78fefc07afad067124b0090aeb83c2521) |
| 12 | `Held` by the rate trigger, woken by a stranger's supply to the market (0.8 s) | [`0x4147b9eb`](https://sepolia.basescan.org/tx/0x4147b9eb871cb0104599271ab6da5be1d08a7de5e2e23fd14b0853ef1448f1b5) | [`0xacf45b48`](https://lasna.reactscan.net/tx/0xacf45b48f5b2f2b777d05a35b7a6f81408957184521644622b83ac90915e1879) | [`0x43053bb6`](https://sepolia.basescan.org/tx/0x43053bb62ff041816ebcf2cd7382093eaa561ba1e1ca0cdeca3b819c47557f21) |
<!-- EVIDENCE:END -->

Pair 3 delivered 46 of 46 requested checks (44 heartbeats, 2 rate moves) before it was retired.

### Speed against a polling keeper

Latency is from the Morpho event to Commuto's callback, both on Base Sepolia's millisecond clock (`timestampMs`).

| Trigger | Samples (s) |
|---|---|
| Pair 4 rate path | 1.2, 2.2, 5.2 |
| Pair 3 rate path | 5.2, 0.8 |
| Pair 2 rate path, an earlier deployment on a busier market | 0.8, 0.8, 1.4, 1.4, 1.6, 1.6, 1.6 |

Median 1.5 s, n = 12. Heartbeat checks cross Lasna's whole-second clock, so only the rate path is timed.

The baseline is [`bench/poller.py`](bench/poller.py), a keeper that polls the market every 15 s or 60 s. On the same event as pair 4 row 3, Commuto answered in 2.2 s; the 15-second poller noticed after 14 s and the 60-second one after 57 s. On a Base mainnet market over ~11 hours, their medians were 6.5 s (n = 26) and 39 s (n = 25), about half the polling period, as expected; one row in each file (307 s and 319 s) is a network outage on the polling machine and is excluded. The raw rows are in [`bench/results/`](bench/results/). A poller's speed is bought with requests; Commuto's comes from the trigger.

## Verify it yourself

```bash
git clone --recursive https://github.com/Cassxbt/commuto && cd commuto
node scripts/verify.mjs                                     # no wallet, no install
BASE_RPC=https://base-rpc.publicnode.com forge test         # 90 tests; any archive RPC for Base works
```

`verify.mjs` reports each claim as `confirmed`, `failed`, `unavailable` (the RPC could not answer) or `reported` (nothing on-chain to check). It exits 1 on a failed claim and 2 if one could not be checked, so a stale README fails it. It also checks the wiring between the two contracts and their Sourcify verification.

The tests need a Base RPC that serves state at the pinned block 66,105,000; `https://mainnet.base.org` also works while that block is recent. They run the whole loop on a Base mainnet fork through Reactive's own Omni test library: real Morpho, real Compound, the real system contract and callback proxy. They pin the unhappy paths as well as the happy ones:

- an attacker-built Morpho market, and collateral Compound cannot take, are refused at deploy;
- dust cannot block a move, and debt is never concentrated onto fewer collaterals;
- a move lands under the LTV cap on both lenders, at Morpho's and at Compound's prices;
- a spread that closes after accrual is refused and disarms, without escalating the backoff;
- a rogue Reactive contract cannot even arm the timer;
- a routine check never emits the Morpho event that would re-trigger it;
- whatever passes the gas gate can complete a move;
- an unfunded Commuto stops receiving checks until it covers its debt.

## Track compliance

| Rule | Where |
|---|---|
| Public, open-source repository | This repository, MIT |
| Deployed contract addresses | Header table |
| Transaction hashes from origin event to callback | [Evidence](#evidence) |
| Reactive transactions and the callbacks they trigger, on-chain | Every evidence row; checked by `scripts/verify.mjs` |
| The reactive contract does real work | It decides what is worth a check: one market's rate, a step size, a throttle, a heartbeat |
| Timers on Base Sepolia use timestamps, not block counts | `minHold`, backoff and lockout are all `block.timestamp` |
| Built during the event | Every commit is from the event window |

## Real vs simplified

| Piece | State |
|---|---|
| Morpho Blue <-> Compound v3 moves, USDC debt | Real contracts. Live on Base Sepolia (WETH collateral); tested on a Base mainnet fork (wstETH and cbETH) |
| Reactive heartbeat and rate trigger, callback delivery | Live on Lasna -> Base Sepolia |
| The rate spike in pair 4 | Made by our second test wallet; Base Sepolia's market is too quiet to spike on its own |
| Mainnet | Not deployed. `deploy/base-mainnet.env.example` holds the settings |
| Aave v3 | Not a lender yet |
| Positions near Compound's borrow factor | Cannot land on Compound (0.80 for wstETH on Base, 0.775 for WETH on Base Sepolia). Commuto saves on rates; it is not a liquidation rescue |
| Scope | One owner, one market, one Commuto per deployment |

## What it costs

Each delivered check is paid twice: in REACT by the Reactive contract on Lasna, and in ETH by Commuto on Base, through Reactive's callback proxy.

- **Measured on testnet:** pair 3's Reactive contract spent about 1.1 lREACT a day, almost all of it on heartbeats.
- **Estimated for Base mainnet** at 0.0145 gwei and ETH at about $1,330 (2026-12-05): a routine check costs Commuto about 0.0000024 ETH. With the heartbeat on, about 110 checks a day, that is about 0.00026 ETH, roughly $0.35 a day, plus about 1.4 REACT. With only the rate trigger, checks happen only when the rate moves.
- **Against a spike:** 15 points of APR on a $50,000 loan is $20.55 a day. One day of avoided spike pays for about eight weeks of Base callback gas (plus ~1.4 REACT a day on Reactive). On a $1,000 loan the heartbeat costs more than it saves, so small loans should run the rate trigger only (`setFeeds(false, true)`).

## Risks

- **Unaudited.** Use a wallet that holds only the loan, and keep the loan small.
- **Account-wide approvals.** Morpho `setAuthorization` and Compound `allow` let Commuto act on every position of that wallet. Commuto only ever touches the one market fixed at deploy, but the approval itself is broad.
- **LTV cap.** `maxLtv` must sit at least 5 points under both Morpho's LLTV and Compound's liquidation factor. Start well under that.
- **The rate trigger reads the rate before the transaction that caused the spike.** Morpho's `AccrueInterest` carries the previous rate, so a spike can be noticed only at the next transaction on that market or the next heartbeat. Pair 4 row 1 shows the spike transaction waking a check anyway, because the rate had already moved since the last request: Commuto quotes live state when it runs.
- **Quotes are forecasts.** A destination on Morpho is quoted at its current rate with the loan added. `execute` quotes again after accrual and refuses if the move no longer pays.
- **Trigger cost.** Anyone can make Morpho emit `AccrueInterest`, and the Reactive contract pays for every delivered event. If that is abused, `setFeeds(true, false)` keeps only the heartbeat.
- **Callback proxy.** Reactive's callback proxy is upgradeable by its owner. The worst it can do is send extra checks and charge Commuto's ETH balance, so keep that balance small.
- **Unfunded means stalled.** If Commuto's balance runs out, the proxy records a debt and stops delivering checks. A top-up and `coverDebt()` resume them.

## Runbook

1. Copy `deploy/lasna-base-sepolia.env.example` (or the mainnet one) to `.env` and set `COMMUTO_OWNER` to the loan wallet. Then `forge script script/Deploy.s.sol --broadcast --slow --account <keystore>`. The script checks the chain ids, the market, the wiring and the owner, and funds both contracts.
2. From the loan wallet: `Morpho.setAuthorization(commuto, true)`, `Comet.allow(commuto, true)`, then `Commuto.register(marketId, maxLtv, minSpreadBps, minHold, maxDebt)`.
3. Watch `Checked` events on Commuto; `quote()` shows what it sees.
4. To stop: `Commuto.revoke()`, then `setAuthorization(commuto, false)` and `allow(commuto, false)`, then `withdraw` the ETH. On Reactive, `setFeeds(false, false)` and `withdraw` the REACT.

## Layout

```
src/Mover.sol             flash-loan move between Morpho and Compound, and the landing-LTV check
src/Commuto.sol           Base destination: quote, gates, receipts, backoff
src/CommutoReactive.sol   Reactive contract: heartbeat and rate trigger
script/Deploy.s.sol       deploys both, in the only order that works, and checks the wiring
scripts/verify.mjs        re-checks this README against both chains
scripts/evidence.py       writes the judge console's evidence from this README
docs/                     the judge console: overview, live console, proof, attacks, how it works
deploy/                   settings for the testnet run and for Base mainnet
bench/poller.py           the polling-keeper baseline
test/                     fork, edge, unit and end-to-end tests
```

Built by cassxbt for the Reactive Omni Buildathon. MIT licence.
