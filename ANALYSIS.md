# The Dijkstra direct-deposit DoS on withdraw-0 protocols

A new denial-of-service that the **Dijkstra hard fork** enables against any
protocol built on the **withdraw-0 trick** with a Plutus ≤ V3 script: an
outsider can permanently brick every unlock transaction for the cost of a
dust deposit. Reproduced end-to-end on a local Dijkstra devnet (see
`scenarios/` and the reproduction section below).

## The trick, and the invariant it silently assumed

The withdraw-0 trick makes batch spending cheap by forwarding a spending
validator's real logic to a **withdrawal (stake) validator**, which the ledger
runs **once per transaction** instead of once per input. Each `spend` handler
does no policy work of its own; it only requires that the transaction carries
a withdrawal from the script's own reward account — conventionally of **0
lovelace**.

Since Shelley, a reward withdrawal has had to drain the account's balance
*exactly*. That is precisely why the trick withdraws **0**: it silently
assumed the account balance is **always 0** — an invariant protocols
maintained by registering the stake credential (so a withdrawal is valid) but
never delegating it (so no staking rewards ever accrue). Every withdraw-0
implementation in existence carries this assumption.

## What Dijkstra changes

- **Consent-free direct deposits (new).** `transaction build
  --direct-deposit STAKE+N` lets *anyone* credit lovelace to *any registered*
  reward account. The ledger only checks the account exists and the network id
  matches (`validateMissingAccountsInDirectDeposits`,
  `validateWrongNetworkInDirectDeposit`) — no signature, no consent from the
  target. Pre-Dijkstra there was no cheap way for a third party to credit
  someone else's reward account (rewards require the owner to delegate;
  treasury payouts require governance; MIR was removed in Conway). **The
  "balance is always 0" invariant is gone.**
- **The strict rule remains for ≤ V3.** Dijkstra relaxes withdrawals to
  `amount <= balance` in "normal mode", but only for transactions containing
  *no* Plutus script ≤ V3. Any ≤ V3 script anywhere in the tx puts it in
  **legacy mode**, where the top-level withdrawal must still equal the
  balance exactly (`WithdrawalAmountsInexactInLegacyMode`).

Net effect: the balance a withdraw-0 transaction must match is now
**attacker-mutable**, while the matching rule stays **strict**.

## The attack

1. The protocol's stake credential is registered (required for withdraw-0).
2. The attacker sends a single `--direct-deposit <protocol reward addr>+1`.
   Cost: 1 lovelace plus one transaction fee (~0.17 ADA at mainnet rates). No
   interaction with the protocol, no consent.
3. Every unlock transaction was built to withdraw 0; the balance is now 1;
   `0 == balance` fails, so the ledger rejects the tx
   (`WithdrawalAmountsInexactInLegacyMode`). The attacker repeats the dust
   deposit each block to keep every unlock failing.

The failure is **phase-1** (ledger validation at submission): the tx never
enters a block, so the victim loses no fee and no collateral. The damage is
pure **liveness** — every UTxO guarded by the trick is frozen.

## Reproduction (re-verified 2026-12-09)

Fresh devnet — cardano-node 11.2.1 (git `90bc1cd`), Dijkstra / protocol
version 12 from epoch 0 — Aiken vault, Plutus V3, 4 locked UTxOs, reward
balance 0.

- `01_happy_path.sh` — one amount-0 withdrawal authorises the batch spend of
  all 4 UTxOs. Succeeds: with balance 0, `0 == 0` is an exact drain.
- `02_dos_direct_deposit.sh` — the attacker (an unrelated wallet, no script
  witness, no consent) deposits 1 lovelace. The *identical* unlock tx still
  **builds** fine but is **rejected at submission** with

  ```
  ShelleyTxValidationError ShelleyBasedEraDijkstra
    ... (WithdrawalAmountsInexactInLegacyMode
        ... (ScriptHashObj <vault script hash>)
        ... Mismatch (RelEQ) {supplied: Coin 0, expected: Coin <live balance>})
  ```

  All UTxOs remain locked.
- `03_recover_and_regrief.sh` — (a) unlocking by withdrawing the *exact live
  balance* works; (b) the attacker re-bricks the re-locked vault for another
  1 lovelace; (c) a deposit that lands between the victim's build and submit
  invalidates the pre-built tx with the same error — the front-run race.
- `04_sustained_dos.sh` — an indefinite stream: pre-signed 1-lovelace
  deposits submitted every 0.05 s deny even the *adaptive* victim (one that
  re-reads the live balance and retries immediately). All 5 attempts were
  rejected (`WithdrawalAmountsInexactInLegacyMode`), the vault stayed locked,
  and the victim's on-chain cost was exactly 0 (phase-1 rejections never
  enter a block); the first attempt after the stream stopped landed. The
  mechanism is insertion-order block application (no fee priority — a
  60k-fee deposit loses a tie to a 24k-fee unlock submitted earlier), so a
  deposit submitted inside the victim's build window always precedes its
  unlock on chain.

## Impact

| Unlock path | Outcome while under attack |
|---|---|
| ≤ V3, withdraws a fixed 0 — **all deployed withdraw-0 builders** | **permanent, deterministic DoS** (one deposit, once, forever) |
| ≤ V3, withdraws the live balance | denied for as long as the attacker keeps paying — one deposit per build window (`04_sustained_dos.sh`); recovers the instant the stream stops |
| pure Plutus V4 (normal mode) | immune (`0 <= balance` always holds) |

The economics differ sharply by victim type: a fixed-0 builder costs the
attacker a *single* deposit, once, forever (nothing can ever drain it); an
adaptive victim must be outbid continuously — the blanket stream has to
put a deposit inside every build window, roughly one fee per second of
denial on mainnet (thousands of ADA per day), while every failed victim
attempt is free.

Deployed implementations emit a fixed withdrawal of 0, so they are
bricked-by-default the moment the fork activates — no contract redeploy is
involved, the brick is purely a property of the transaction the protocol's
off-chain builder emits. On-chain there is nothing to fix: the `spend` check
is presence-only (any amount passes), and the deposits themselves cannot be
blocked (the reward address is the public script hash). Fixes must remove the
*dependence* on the balance — at minimum, builders should sweep the live
balance instead of 0; see `README.md` → *Mitigations*.

> Based on cardano-node 11.2.1 (pre-release) and cardano-ledger `54e24ba`;
> names/flags may shift before the mainnet hard fork (targeted Q1 2027,
> pending governance), so re-verify against the release that actually forks.
