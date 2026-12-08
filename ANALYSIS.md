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

This reproduces on the devnet in `scenarios/02_dos_direct_deposit.sh`.

### Severity depends on one implementation detail

The ledger failure here is a **phase-1** (ledger) failure: the transaction is
**invalid and never included**, so the victim pays **no fee and loses no
collateral**. The damage is therefore to **liveness/availability**, not funds —
*provided the funds are still recoverable*. Whether they are depends on the
on-chain spend check:

- **Amount-agnostic spend check (presence only — the common and recommended
  form, and what `vault.ak` does):** the validator accepts a withdrawal of *any*
  amount. The victim can recover by withdrawing the **actual current balance**
  instead of 0 (shown in `03_recover_and_regrief.sh`). Outcome: **recoverable;
  degraded availability + a front-run race** (section 4).

- **Amount-constrained spend check (validator hard-requires the withdrawal
  amount to be `0`):** recovery by draining is impossible, because draining
  needs amount = balance ≠ 0, which the validator forbids. Outcome: **permanent
  freeze** until the balance is somehow returned to 0 — which an outsider can
  prevent indefinitely. **This is the dangerous case.** Any "defensive"
  `amount == 0` check turns a liveness nuisance into a fund-freeze.

## 3. Who is actually in danger (scoping)

**Not** "all Plutus V3 scripts." The conjunction required is narrow:

- Uses the **withdraw-0 / forwarding pattern** with a **≤ V3** stake-withdrawal
  script as the once-per-tx anchor; **and**
- The spending transaction fixes the withdrawal to **0** (off-chain), rather
  than to the live balance.

Then:

| Spend check constrains amount to 0? | Result |
|---|---|
| No (presence only) | Recoverable; availability DoS + front-run race |
| Yes (`amount == 0`) | **Permanent freeze** (funds locked) |

**Not affected:** ordinary staking/withdrawal scripts that already withdraw the
real balance; protocols whose once-per-tx anchor is a **mint** or a
**protocol-owned input** rather than a withdrawal; and pure-**V4** transactions
(normal mode, `0 <= balance`). A single V3 script in the tx re-arms legacy mode,
so "mostly V4 but one V3 helper" is still exposed.

You **cannot** prevent the deposits: the reward address is public (it is the
script hash) and the ledger accepts deposits from anyone. Mitigation must remove
the *dependence* on the balance, not try to block deposits.

## 4. Residual risk even with an amount-agnostic check

With a presence-only spend check you can always withdraw the live balance, but:

- The balance is third-party-mutable, so a deposit that lands **between the
  victim building the tx and it being applied** invalidates that specific tx
  (`03_recover_and_regrief.sh` part (c)). The victim just resubmits.
- Cardano has **no deterministic fee-based front-running** (no priority gas
  auction), and each deposit costs the attacker a real fee, so this is a weak,
  costly, *probabilistic* grief — occasional resubmits, not a freeze. High-
  throughput protocols barely notice; low-frequency high-value vaults are
  annoyed, not bricked.

## 5. Mitigations (ranked)

### M1 — Withdraw the *actual* balance, never a hard-coded 0  ·  off-chain, no redeploy
If the spend validator only checks **presence** of the withdrawal (it should),
the transaction builder can withdraw `balance` instead of `0`. Validator passes;
exact-drain satisfied. **Verified**: `03_recover_and_regrief.sh` (a) unlocks
with amount = live balance. Make it routine — always sweep the balance to the
protocol treasury/fee — so deposits become harmless donations.
*Limitation:* the front-run race in §4 (retry on the rare collision). No
contract change needed.

### M2 — Never constrain the withdrawal amount on-chain  ·  contract review / redeploy
Audit the spend validator: it must check only that the withdrawal **credential**
is present, never that the **amount** equals 0. Removing an `amount == 0` check
is what separates "annoying" (M1 applies) from "funds frozen." This is the
single most important code-level check for existing V3 protocols.

### M3 — Replace the withdraw-0 anchor with a Dijkstra **guard script (CIP-112)**  ·  redesign
Dijkstra ships guard scripts (`GuardingPurpose` / `RequireGuard`, tx-body
`guards` / `requiredTopLevelGuards`): a script that runs **once per transaction**
without spending or minting — purpose-built for the "run shared logic once" need
that withdraw-0 was a hack for. Guards involve **no reward account**, so there is
no balance to perturb and no exact-drain rule. This is the intended, structural
fix. *Cost:* new script type + off-chain plumbing; the spend validators forward
to a required guard instead of a withdrawal.

### M4 — Move the unlock to pure **Plutus V4** (normal mode)  ·  recompile, post-Dijkstra
If **every** script in the unlock tx is ≥ V4, the tx is in normal mode where
`0 <= balance` holds, so withdraw-0 is valid at any balance. **Code-verified**
via the `RelLTEQ` path; not runtime-tested here (V4 currently has the same
primitives as V3, so recompilation is the main work). *Sharp edge:* one V3
script anywhere in the tx re-arms legacy mode — all-or-nothing.

### M5 — Use a mint/burn (or protocol-owned input) as the forwarding anchor  ·  redesign
Instead of "a withdrawal from my credential exists," require "this tx mints
token X from the central policy" (policy runs once per tx) or "this
protocol-owned UTxO is spent." Neither is tied to a mutable reward balance.
Robust, but adds a token round-trip or single-UTxO contention.

### M6 — (promising, **needs verification**) Put the withdraw-0 in a CIP-118 **sub-transaction**
In the ledger, legacy-mode **sub-transaction** withdrawals are checked with
`<= balance` (`validateWithdrawalsAgainstOriginalAccounts` → `checkLegacy` uses
`withdrawalsThatExceedAccountBalance`), while only **top-level** withdrawals must
exact-drain. A 0-withdrawal carried in a sub-transaction would then be valid even
with a non-zero balance, in legacy mode, without V4. This is a code-reading, not
yet demonstrated here, and depends on which withdrawals set the spend validators
observe in nested-tx context — **verify on-chain before relying on it.**

## 6. Recommendation

- **Immediate (any V3 withdraw-0 protocol):** apply **M2** (audit out any
  `amount == 0` on-chain check) and **M1** (builders withdraw the live balance /
  sweep it). Together these take the worst case from *funds frozen* to a minor,
  self-healing availability nuisance — with no on-chain redeploy if the
  validator was already amount-agnostic.
- **Next design iteration:** migrate the forwarding anchor off the reward
  account entirely — **M3 (guards)** preferred, **M5 (mint)** as a pre-guard
  option — and compile the unlock path to **V4 (M4)** so it runs in normal mode.

## Verification status

| Claim | How verified |
|---|---|
| Legacy mode on any ≤V3 script; exact-drain `RelEQ` | ledger `Dijkstra.hs`, `Rules/Entities.hs` + devnet run |
| Normal mode allows `0 <= balance` (`RelLTEQ`) | ledger `State/Account.hs` (code) |
| Direct deposit needs no consent | ledger `Rules/Entities.hs` + devnet run (attacker = utxo2) |
| Attack freezes amount-0 unlock | `scenarios/02_dos_direct_deposit.sh` |
| Recovery via actual-balance withdrawal (M1) | `scenarios/03_recover_and_regrief.sh` (a) |
| Front-run race | `scenarios/03_recover_and_regrief.sh` (c) |
| Guards (CIP-112) exist (M3) | ledger `Dijkstra/Scripts.hs`, `TxBody.hs` (code) |
| Sub-tx partial withdrawal in legacy mode (M6) | ledger `Rules/Entities.hs` (code) — **not run** |

> Based on cardano-node 11.2.1 (pre-release) and cardano-ledger `54e24ba`.
> Names/flags may shift before the mainnet hard fork (targeted Q1 2027, pending
> governance), so re-verify against the release that actually forks.
