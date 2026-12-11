# Defending withdraw-0 protocols against the Dijkstra direct-deposit DoS

Constraint: **no node or ledger change**. Off-chain builders may change; if
contracts change, the replacement is observer (guard) scripts. Goal: the cheapest fix that the whole ecosystem
can roll out before the hard fork. The attack itself is described in
`ANALYSIS.md`.

Every claim below is tagged **[devnet]** (reproduced by a script in
`scenarios/` on cardano-node 11.2.1, Dijkstra pv12) or **[source]** (read in
cardano-ledger `54e24ba`, including its own test suite).

## Recommendation in one paragraph

1. **Before the fork, every withdraw-0 off-chain builder should withdraw the
   account's live balance instead of a hard-coded 0, and on a
   `WithdrawalAmountsInexactInLegacyMode` rejection rebuild immediately with
   the `expected` amount the node reports.** No contract change, no redeploy,
   no re-audit. This removes the 0.17 ADA "freeze forever" attack. What remains
   is a paid stream that costs the attacker about 14,000 ADA/day for as long as
   it runs. The victim pays nothing for failed attempts.
2. Protocols that want **full immunity** replace withdraw-0 with an
   **observer (guard) script**. It is a mechanical change and removes the
   reward account from the design, but it needs Plutus V4, a re-review, and a
   fund migration to the new address.
3. Before the fork, every protocol must check that **nothing on-chain pins the
   withdrawal amount to 0**. If something does, step 1 is impossible and that
   protocol must migrate before the fork (see the audit checklist).

## Without changing the contracts: change how transactions are built

### 1a. Withdraw the live balance instead of 0. Recommended, works for everyone. [devnet]

In legacy mode (any V1–V3 script in the tx) the top-level withdrawal must
equal the account balance exactly. The spend-side check of every common
withdraw-0 implementation only tests that the withdrawal is *present*, not
its amount (`pairs.has_key`, or index-based lookups as in
`anastasia-labs/aiken-design-patterns`). So withdrawing the actual balance
passes on-chain and satisfies the ledger. The swept dust lands in the
builder's change output. `03_recover_and_regrief.sh` (a) shows it.

Change in builders and SDK helpers: `withdraw(stakeAddr, 0)` →
`withdraw(stakeAddr, queryRewardBalance(stakeAddr))`.

### 1b. Learn the balance from the node's rejection. Recommended, free. [devnet]

A balance read from the chain tip misses deposits still in the mempool. An
attacker who keeps one deposit pending per block (about 716 ADA/day on
mainnet) defeats a tip-reading builder. When the node rejects the unlock, the
failure includes `Mismatch (RelEQ) {supplied: …, expected: Coin N}`, where
`N` is the balance *in the node's mempool state*, pending deposits included.
The builder should parse `N`, rebuild, and resubmit at once.
`08_feedback_builder.sh`: the tip still showed 0 with a 7-lovelace deposit
pending; the rejection reported 7; the rebuilt tx landed on the second
submission.

Builders on Ogmios/Kupo stacks can get the same effect by subtracting pending
deposits seen through mempool monitoring (LocalTxMonitor). `cardano-cli`
cannot list mempool contents, so the rejection-feedback loop is the
tooling-free version.

### What the attacker still has to pay against 1a + 1b

Blocks apply transactions in mempool arrival order, with no fee priority
[devnet, `04_sustained_dos.sh`]. To deny a feedback builder, a deposit must
reach the block producer *inside* each rebuild window. Mainnet figures, with a
233-byte deposit tx costing 0.166 ADA:

| Victim's builder | Attacker must | Mainnet cost to keep the victim out |
|---|---|---|
| Fixed 0 (current default) | deposit once | **0.17 ADA, forever** |
| 1a, tip-read balance | 1 deposit per block | ~716 ADA/day |
| 1a + 1b, ~1 s rebuild | 1 deposit per rebuild window | ~14,000 ADA/day (≈28,000 at 0.5 s) |

Failed victim attempts are phase-1 rejections and cost the victim nothing.
Denial ends the moment the attacker stops paying, and all deposited dust goes
to the victim. Residual risk: a well-funded attacker can still delay a specific
protocol for hours. Only the observer migration removes that.

### Investigated and ruled out

- **Nested (sub-)transactions** [source]. V1–V3 scripts cannot run in a
  sub-transaction: context translation fails with `UnsupportedScriptInSubTx`
  (`TxInfo.hs`; tested in `TxInfoSpec` and `SubUtxowSpec`). They can run in a
  top-level tx that *has* sub-transactions, but they only see the top-level
  body. Sub-tx withdrawals may be partial even in legacy mode (`checkLegacy`
  only enforces sum ≤ original balance). Legacy mode even lets the top level
  withdraw from an account that a sub-tx registered ("Top transaction can
  drain an account registered by a sub-transaction, in legacy mode",
  `EntitiesSpec`). However, any sub-tx withdrawal, registration or
  unregistration of the vault's *script* credential needs that V3 script as a
  witness inside the sub-tx, which is forbidden. A sub-tx can only *deposit*
  into the account (no witness needed), which never helps. So there is no
  partial-withdrawal route for a V3 withdraw-0 credential.
- **Registering and withdrawing in the same top-level tx** [source].
  Top-level withdrawals are checked against the account state *before* that
  tx's own certificates run (`ENTITIES`), so the account must already exist.
- **Attacker bundling a deposit with V3 activity** [devnet]. A tx carrying
  direct deposits (or account-balance intervals, or script guards) cannot run
  any V1–V3 script (`DirectDepositsNotSupported`, `guardDijkstraFeaturesForPlutusV1toV3`).
  This constrains the attacker, not the victim.
- **Just-in-time registration** (unregister the account at rest; register it
  in tx1, then unlock + unregister in tx2). This works only if the protocol's
  publish handler allows it. It breaks concurrency for any shared protocol,
  because users' register/unregister pairs collide on the single shared
  account. If anyone may register the credential, the attacker simply
  registers it and deposits, and the victim is back to 1a/1b. Usable only by
  single-operator batchers. Not recommended.
- **Pre-signing candidate txs for several balances.** They all spend the same
  inputs, so the mempool accepts only one, and the attacker picks the deposit
  amount.

## On-chain change: replace withdraw-0 with observer (guard) scripts

When the contracts can be changed, the clean replacement for withdraw-0 is a
CIP-112 **guard** (observer) script: the transaction lists the script's hash
as a required guard, the ledger runs it once per transaction, and the spend
handler only checks that its own hash is among the tx's guards. No reward
account is involved, so there is nothing to deposit into and no balance to
drain. The attack has no target.

Mechanical migration, the same for every withdraw-0 usage:

- **spend handler:** "my credential is in the tx's withdrawals" becomes "my
  script hash is in the tx's guards".
- **withdraw handler:** its body moves unchanged to the guard purpose (the
  once-per-tx policy).
- **off-chain:** drop the 0-lovelace withdrawal and add the script as a
  guard. No stake-address registration or deposit is needed at deployment.

Constraints [source]:

- **Plutus V4 only.** The ledger accepts only native or Plutus V4 guard
  scripts (`GuardScriptHashesNotSupported` for V1–V3). A V3 validator cannot
  see guards at all, so this needs a V4 port. Aiken (v1.1.24 and current
  `main`) targets only V3 today; Plinth/Plutarch V4 means writing against the
  new context types, so the result needs review and a fund migration to the
  new address.
- **No V1–V3 scripts in the same transaction.** A tx that uses guards cannot
  run any V1–V3 script (`guardDijkstraFeaturesForPlutusV1toV3`). Protocols
  that compose with V3 contracts (oracles, DEXes, older inputs) cannot batch
  with them in one tx until those are ported too.

Until that tooling exists, the builder changes above are the defense, and
the old deployment keeps using them until it is drained.

## Per-protocol audit checklist (do this before the fork)

1. **Does any on-chain code constrain the withdrawal amount?** (e.g.
   `amount == 0`, or `validate_withdraw_with_amount` callbacks that check it)
   If yes, 1a is impossible: one 1-lovelace deposit freezes the funds
   **permanently**. Unless the withdraw handler can drain the account in a
   separate withdrawal-only tx, this protocol must move its funds out
   **before the fork**: to an observer-based version if V4 tooling is ready,
   otherwise to a safe holding address.
2. **Does the off-chain code hard-code 0?** Switch to 1a + 1b. This applies to
   SDK helpers too (Lucid/Mesh/Blaze/etc.), which is the highest-leverage
   place to fix it.
3. **Does the protocol share transactions with other V1–V3 scripts?**
   Relevant to an observer migration: a tx with guards cannot run any V1–V3
   script.
4. **Monitoring:** alert when the protocol's reward account balance becomes
   non-zero. Any deposit there is now a signal of attack.

## Out of scope by request

Ledger-side fixes (exempting 0 from the legacy exact-drain rule; requiring
consent for direct deposits into script accounts) would protect every
deployment at once, but they require a node change.
