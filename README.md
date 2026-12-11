# withdraw-0 on Dijkstra — a direct-deposit DoS

A local **Cardano Dijkstra** devnet plus an **Aiken** protocol that uses the
**withdraw-0 trick**, used to demonstrate a denial-of-service that the Dijkstra
era newly enables.

## TL;DR of the finding

The withdraw-0 trick makes each spending validator cheap by forwarding its real
logic to a **withdrawal (stake) validator** that the ledger runs once per
transaction. Each `spend` just checks "is there a withdrawal from my own script
credential?" — conventionally a withdrawal of **0** lovelace.

Two Dijkstra facts combine into a DoS:

1. **Legacy exact-drain rule.** A transaction that uses any Plutus **≤ V3**
   script is in *legacy mode*, and in legacy mode the top-level reward
   withdrawal must drain the reward account **exactly**
   (`WithdrawalAmountsInexactInLegacyMode`). A withdrawal of 0 is only exact
   when the account balance is 0.
2. **Consent-free direct deposits.** Dijkstra's `--direct-deposit` lets *anyone*
   add lovelace to *any registered* reward account, with no signature from that
   account.

So an attacker deposits **1 lovelace** into the vault's reward account. The
balance is no longer 0, every amount-0 unlock becomes invalid, and all funds
guarded by the trick freeze. Recovery is possible only by withdrawing the exact
live balance — which the attacker can bump again for ~1 lovelace per block,
making the grief cheap, repeatable and front-runnable.

> This only work for Plutus V1–V3 validators. A pure-V4 transaction is in "normal mode" 
> where partial withdrawals are allowed, so the exact-drain trigger does not apply.

## Layout

```
protocol/              Aiken project (Plutus V3)
  validators/vault.ak  spend (forwarder) + withdraw (policy) + publish (register)
devnet/
  start.sh             boots a 1-pool devnet forced into Dijkstra (pv 12) at epoch 0
  env/                 generated devnet (keys, genesis, socket) — created by start.sh
scenarios/
  lib.sh               shared env + helpers (cardano-cli dijkstra wrappers)
  00_setup.sh          build vault, register its reward account, lock N UTxOs
  01_happy_path.sh     batch-spend all UTxOs with one amount-0 withdrawal (works)
  02_dos_direct_deposit.sh   attacker bricks the vault for 1 lovelace
  03_recover_and_regrief.sh  exact-drain recovery, then cheap re-grief + front-run
  04_sustained_dos.sh        deposit stream denies even adaptive retries, forever-ish
  08_feedback_builder.sh     defense: rebuild with the balance the node reports
  run_all.sh           runs the whole sequence
```

## Running it

```bash
# 1. Boot the devnet (foreground; leave it running). Dijkstra, protocol v12.
devnet/start.sh

# 2. In another shell, run the scenarios.
scenarios/run_all.sh
# ...or one at a time: scenarios/00_setup.sh 4 && scenarios/01_happy_path.sh && ...
```

### Versions

- `cardano-node` / `cardano-cli` **11.2.1** (first release with the Dijkstra
  feature set usable: Plutus V4 context, nested transactions, direct deposits).
  Fetched into `.bin/` by `devnet/fetch-node.sh`.
- `aiken` **v1.1.24**, `aiken-lang/stdlib` **v4.0.0**, Plutus **V3**.

The devnet enables the era with `ExperimentalHardForksEnabled: true` +
`TestDijkstraHardForkAtEpoch: 0` and starts `shelley-genesis` at protocol
version 12.

## The validator in one paragraph

`protocol/validators/vault.ak` is a single multi-validator, so `spend`,
`withdraw` and `publish` share one script hash. `spend` only asserts the tx
withdraws from that same hash's reward account (the trick). `withdraw` runs once
and enforces the real policy — every vault input must be signed by the owner in
its datum. `publish` exists only because Dijkstra requires a script witness even
to *register* the script's reward account.

## Defenses

See `DEFENSES.md`. In short:

1. **Now, builders only:** withdraw the live reward balance instead of 0, and
   on `WithdrawalAmountsInexactInLegacyMode` rebuild with the `expected`
   amount the node reports. This turns a 0.17 ADA permanent freeze into a
   stream costing the attacker ~14k ADA/day.
2. **Full immunity, contract change:** replace withdraw-0 with an observer
   (guard) script. Needs Plutus V4, so it waits on V4 tooling and a
   re-review.
