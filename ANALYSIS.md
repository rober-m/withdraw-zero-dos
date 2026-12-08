# Are Plutus V3 scripts in danger after Dijkstra? Analysis & mitigations

## 1. What actually changed in Dijkstra

The "exact-drain" rule is **not new**. Since Shelley, a reward withdrawal has
had to withdraw the account's *entire* balance — that is exactly why the
withdraw-0 trick has always withdrawn **0**: it relied on the account balance
being **0**. Protocols kept it at 0 by registering the stake credential (so the
withdrawal is valid) but **never delegating** it (so staking rewards never
accrue). That "balance is always 0" invariant is what made the trick safe.

Two Dijkstra changes bear on this:

- **New capability — consent-free direct deposits.** `transaction build
  --direct-deposit STAKE+N` lets *anyone* credit lovelace to *any registered*
  reward account. The ledger only checks the account exists and the network id
  matches (`validateMissingAccountsInDirectDeposits`,
  `validateWrongNetworkInDirectDeposit`); there is **no signature or consent**
  from the target account. Pre-Dijkstra there was no cheap way for a third party
  to credit someone else's reward account (rewards need the owner to delegate;
  treasury payouts need governance; MIR was removed in Conway).
  **This removes the "always 0" invariant the trick depended on.**

- **Relaxation that does NOT help V3 — legacy vs normal mode.** The withdrawal
  check now has two modes (ledger `State/Account.hs`):
  - **normal mode:** `withdrawalAmount <= balance` (`RelLTEQ`) — partial
    withdrawals, including 0, are allowed.
  - **legacy mode:** `withdrawalAmount == balance` (`RelEQ`) — the old
    exact-drain, failing with `WithdrawalAmountsInexactInLegacyMode`.

  A transaction is in **legacy mode whenever it uses *any* Plutus ≤ V3 script**
  (`dsattPlutusLegacyMode = not (null (filter (<= PlutusV3) languagesUsed))`).
  So the relaxation is reserved for pure-V4 transactions; **every V3 protocol
  stays on the strict exact-drain rule.**

Net effect: the balance a V3 withdraw-0 tx must match is now **attacker-mutable**,
while the matching rule stays **strict**.

## 2. The attack, precisely

1. The protocol's stake/withdraw script is registered (required for withdraw-0).
2. Attacker sends one `--direct-deposit <protocol reward addr>+1`. Cost: 1
   lovelace + ~0.17 ADA fee. No interaction with the protocol, no consent.
3. The protocol's unlock tx uses a V3 script → legacy mode → the top-level
   withdrawal must equal the balance. It was built to withdraw **0**; balance is
   now **1**; the ledger rejects it (`WithdrawalAmountsInexactInLegacyMode`).

This reproduces on the devnet in `scenarios/02_dos_direct_deposit.sh`. The
failure is **phase-1** (ledger): the tx is invalid and never included, so the
victim pays no fee and loses no collateral. The damage is to **liveness**.

## 3. Is the DoS "always possible"?

The question reduces to **what amount the off-chain builder withdraws** — there
is nothing to fix on-chain (a presence-only spend check, the normal form,
already accepts any amount). Three cases:

### (a) Naive builder — withdraws a fixed `0` → YES: deterministic & permanent

The attacker keeps the balance `> 0` continuously (one dust deposit per block,
trivially cheap). `0 == balance` is then never satisfiable, so **every unlock
fails, forever, no recovery.** This is the case that matters, because **every
withdraw-0 contract in existence was written to withdraw `0`** — so every one of
them is broken-by-default the instant the fork activates, until its *off-chain*
builders are changed. No contract redeploy is even involved; the brick is purely
a property of the transaction the protocol emits.

### (b) Balance-adaptive builder — withdraws the live balance → NO: a griefing race

The victim can always drain the *actual* balance (shown in
`03_recover_and_regrief.sh` (a)), so **funds are never frozen**. But in legacy
mode the withdrawal amount is a fixed field that must equal the balance *at
application time*, and the balance is third-party-mutable — so **there is no
transaction the victim can build that is guaranteed to succeed**: any
`W = observed balance` is invalidated by a deposit that lands first
(`03_...(c)`). The attacker can deny *any given attempt* but not *all* attempts
— Cardano has no deterministic fee-priority front-running, and each deposit
costs a real fee, so the victim retries against the fresh balance and eventually
lands. Net: **unpredictable latency / forced retries, not a lock.** For a batcher
or anything needing reliable inclusion, that degraded liveness is still a real
availability attack; for a low-frequency vault it is a nuisance.

### (c) Pure Plutus V4 (normal mode) → NO: immune

The fork also unlocks the escape. Normal mode checks `W <= balance`, so
`withdraw 0` is valid at *any* balance (`0 <= balance`). Deposit all you want; it
stays valid. **A single ≤V3 script anywhere in the tx re-arms legacy mode**, so
immunity is all-or-nothing on V4.

### Summary

| Unlock path | Attacker outcome |
|---|---|
| ≤V3, withdraws fixed `0` (**all deployed withdraw-0 today**) | **Permanent, deterministic DoS** |
| ≤V3, withdraws live balance | Persistent griefing race (recoverable) |
| Pure V4 (normal mode), or non-withdrawal anchor | Immune |

So, scoped to **Plutus V3**: the fork turns the "balance is 0" invariant — which
*every* withdraw-0 implementation assumes — into something any outsider can
cheaply and permanently falsify. In the only form that is actually deployed
(builders that emit `withdraw 0`), the DoS is **always possible and permanent**.
It stops being so only by leaving the fixed-0 assumption (case b, a race) or
leaving legacy mode entirely (case c, immune). You **cannot** prevent the
deposits themselves — the reward address is the public script hash — so every
fix below removes the *dependence* on the balance rather than blocking deposits.

## 5. Mitigations (ranked)

### M1 — Withdraw the *actual* balance, never a hard-coded 0  ·  off-chain, no redeploy
Since the spend check is presence-only, the transaction builder can withdraw the
live `balance` instead of `0`. Validator passes; exact-drain satisfied. This is
the *minimum* change that stops the **permanent** DoS (case a) — it downgrades it
to the **race** (case b). **Verified**: `03_recover_and_regrief.sh` (a) unlocks
with amount = live balance. Make it routine — always sweep the balance to the
protocol treasury/fee — so deposits become harmless donations. *Limitation:* the
front-run race remains (retry on collision); no contract change needed, but every
off-chain builder/indexer/wallet path that emits the unlock must be updated.

### M2 — Replace the withdraw-0 anchor with a Dijkstra **guard script (CIP-112)**  ·  redesign
Dijkstra ships guard scripts (`GuardingPurpose` / `RequireGuard`, tx-body
`guards` / `requiredTopLevelGuards`): a script that runs **once per transaction**
without spending or minting — purpose-built for the "run shared logic once" need
that withdraw-0 was a hack for. Guards involve **no reward account**, so there is
no balance to perturb and no exact-drain rule. This is the intended, structural
fix. *Cost:* new script type + off-chain plumbing; the spend validators forward
to a required guard instead of a withdrawal.

### M3 — Move the unlock to pure **Plutus V4** (normal mode)  ·  recompile, post-Dijkstra
If **every** script in the unlock tx is ≥ V4, the tx is in normal mode where
`0 <= balance` holds, so withdraw-0 is valid at any balance — fully immune (case
c). **Code-verified** via the `RelLTEQ` path; not runtime-tested here (V4
currently has the same primitives as V3, so recompilation is the main work).
*Sharp edge:* one V3 script anywhere in the tx re-arms legacy mode —
all-or-nothing.

### M4 — Use a mint/burn (or protocol-owned input) as the forwarding anchor  ·  redesign
Instead of "a withdrawal from my credential exists," require "this tx mints
token X from the central policy" (policy runs once per tx) or "this
protocol-owned UTxO is spent." Neither is tied to a mutable reward balance.
Robust, but adds a token round-trip or single-UTxO contention.

### M5 — (promising, **needs verification**) Put the withdraw-0 in a CIP-118 **sub-transaction**
In the ledger, legacy-mode **sub-transaction** withdrawals are checked with
`<= balance` (`validateWithdrawalsAgainstOriginalAccounts` → `checkLegacy` uses
`withdrawalsThatExceedAccountBalance`), while only **top-level** withdrawals must
exact-drain. A 0-withdrawal carried in a sub-transaction would then be valid even
with a non-zero balance, in legacy mode, without V4. This is a code-reading, not
yet demonstrated here, and depends on which withdrawals set the spend validators
observe in nested-tx context — **verify on-chain before relying on it.**

## 6. Recommendation

- **Immediate (every deployed V3 withdraw-0 protocol):** apply **M1** — change
  the off-chain builders to withdraw the *live balance*, not `0`. This is what
  turns the permanent, deterministic brick (case a) into a recoverable race
  (case b), and needs no on-chain redeploy. It is urgent precisely because the
  break is automatic at fork activation and affects contracts that cannot be
  changed, only re-driven off-chain.
- **To actually remove the attack (not just the freeze):** leave legacy mode.
  Migrate the forwarding anchor off the reward account — **M2 (guards, CIP-112)**
  preferred as the intended Dijkstra replacement, **M4 (mint)** as an option that
  works today — and/or compile the unlock path to **V4 (M3)** so it runs in
  normal mode and withdraw-0 is valid at any balance. These are immune, not just
  recoverable.

## Verification status

| Claim | How verified |
|---|---|
| Legacy mode on any ≤V3 script; exact-drain `RelEQ` | ledger `Dijkstra.hs`, `Rules/Entities.hs` + devnet run |
| Normal mode allows `0 <= balance` (`RelLTEQ`) | ledger `State/Account.hs` (code) |
| Direct deposit needs no consent | ledger `Rules/Entities.hs` + devnet run (attacker = utxo2) |
| Attack freezes amount-0 unlock | `scenarios/02_dos_direct_deposit.sh` |
| Recovery via actual-balance withdrawal (M1) | `scenarios/03_recover_and_regrief.sh` (a) |
| Front-run race | `scenarios/03_recover_and_regrief.sh` (c) |
| Guards (CIP-112) exist (M2) | ledger `Dijkstra/Scripts.hs`, `TxBody.hs` (code) |
| Sub-tx partial withdrawal in legacy mode (M5) | ledger `Rules/Entities.hs` (code) — **not run** |

> Based on cardano-node 11.2.1 (pre-release) and cardano-ledger `54e24ba`.
> Names/flags may shift before the mainnet hard fork (targeted Q1 2027, pending
> governance), so re-verify against the release that actually forks.
