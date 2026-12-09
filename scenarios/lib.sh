#!/usr/bin/env bash
# Shared environment and helpers for the withdraw-0 DoS scenarios.
# Source this from each scenario script: `source "$(dirname "$0")/lib.sh"`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_DIR="$ROOT/devnet/env"
BIN="$ROOT/.bin/node-11.2.1/bin"
WORK="$ROOT/scenarios/work"          # derived addresses, scripts, tx artifacts
BP="$ROOT/protocol/plutus.json"

export CARDANO_NODE_SOCKET_PATH="$ENV_DIR/socket/node1/sock"
MAGIC=42
CLI() { "$BIN/cardano-cli" dijkstra "$@"; }
CLI_TOP() { "$BIN/cardano-cli" "$@"; }   # era-agnostic subcommands (hash, etc.)

mkdir -p "$WORK"

# --- Key / address material (generated once by 00_setup.sh) ----------------
VAULT_SCRIPT="$WORK/vault.plutus"        # the compiled multi-validator (spend+withdraw)
VAULT_ADDR_FILE="$WORK/vault.payment.addr"
VAULT_STAKE_FILE="$WORK/vault.reward.addr"

# A "user" wallet (owns and unlocks vault UTxOs) and an "attacker" wallet.
USER_SKEY="$ENV_DIR/utxo-keys/utxo1/utxo.skey"
USER_VKEY="$ENV_DIR/utxo-keys/utxo1/utxo.vkey"
USER_ADDR="$(cat "$ENV_DIR/utxo-keys/utxo1/utxo.addr")"
ATK_SKEY="$ENV_DIR/utxo-keys/utxo2/utxo.skey"
ATK_VKEY="$ENV_DIR/utxo-keys/utxo2/utxo.vkey"
ATK_ADDR="$(cat "$ENV_DIR/utxo-keys/utxo2/utxo.vkey" >/dev/null; cat "$ENV_DIR/utxo-keys/utxo2/utxo.addr")"

owner_keyhash() {
  CLI address key-hash --payment-verification-key-file "$USER_VKEY"
}

# Redeemer/datum JSON (single-constructor record VaultDatum{owner})
unit_redeemer() { echo '{"constructor":0,"fields":[]}'; }
vault_datum()   { printf '{"constructor":0,"fields":[{"bytes":"%s"}]}' "$1"; }

# --- Query helpers ---------------------------------------------------------
tip_json()  { CLI query tip --testnet-magic "$MAGIC"; }
utxo_json() { CLI query utxo --address "$1" --testnet-magic "$MAGIC" --output-json; }

# Largest pure-ADA UTxO at an address -> "txid#ix"
biggest_utxo() {
  utxo_json "$1" | jq -r '
    to_entries
    | map(select(.value.value | keys == ["lovelace"]))
    | max_by(.value.value.lovelace) | .key'
}

# Reward-account balance for the vault stake-script credential (lovelace).
vault_reward_balance() {
  CLI query stake-address-info \
    --address "$(cat "$VAULT_STAKE_FILE")" \
    --testnet-magic "$MAGIC" --output-json 2>/dev/null \
    | jq -r '(.[0].rewardAccountBalance // 0)'
}

protocol_params() {
  CLI query protocol-parameters --testnet-magic "$MAGIC" --out-file "$WORK/pp.json"
  echo "$WORK/pp.json"
}

submit() { CLI transaction submit --tx-file "$1" --testnet-magic "$MAGIC"; }

# Wait until a given address shows at least N UTxOs (chain to settle).
wait_for_utxo_count() {
  local addr="$1" want="$2" tries="${3:-60}"
  for _ in $(seq 1 "$tries"); do
    local n; n=$(utxo_json "$addr" | jq 'length')
    [ "$n" -ge "$want" ] && return 0
    sleep 1
  done
  return 1
}

hr() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

# Lock N fresh vault UTxOs (5 ADA each) owned by the user. Assumes 00_setup.sh
# has already built the script/address/datum artifacts.
lock_vault() {
  local n="$1" each=5000000 owner datum addr in outs=()
  owner="$(cat "$WORK/owner.hash")"
  addr="$(cat "$VAULT_ADDR_FILE")"
  datum="$WORK/datum.json"; vault_datum "$owner" > "$datum"
  in="$(biggest_utxo "$USER_ADDR")"
  local i; for i in $(seq 1 "$n"); do
    outs+=(--tx-out "$addr+$each" --tx-out-inline-datum-file "$datum")
  done
  CLI transaction build --tx-in "$in" "${outs[@]}" \
    --change-address "$USER_ADDR" --testnet-magic "$MAGIC" --out-file "$WORK/relock.raw" >/dev/null
  CLI transaction sign --tx-file "$WORK/relock.raw" \
    --signing-key-file "$USER_SKEY" --testnet-magic "$MAGIC" --out-file "$WORK/relock.signed"
  submit "$WORK/relock.signed" >/dev/null
  wait_for_utxo_count "$addr" "$n"
}

# Drain the vault reward account back to 0 (needed before an amount-0 demo if a
# previous run left dust in it). A withdrawal-only tx: the `withdraw` handler
# sees no vault inputs, so its per-input policy is vacuously satisfied.
drain_reward() {
  local bal stake owner in coll
  bal="$(vault_reward_balance)"
  [ "$bal" = "0" ] || [ "$bal" = "null" ] && return 0
  stake="$(cat "$VAULT_STAKE_FILE")"; owner="$(cat "$WORK/owner.hash")"
  in="$(biggest_utxo "$USER_ADDR")"; coll="$(biggest_utxo "$USER_ADDR")"
  CLI transaction build \
    --tx-in "$in" --tx-in-collateral "$coll" \
    --withdrawal "$stake+$bal" \
    --withdrawal-script-file "$VAULT_SCRIPT" \
    --withdrawal-redeemer-value "$(unit_redeemer)" \
    --required-signer-hash "$owner" \
    --change-address "$USER_ADDR" --testnet-magic "$MAGIC" --out-file "$WORK/drain.raw" >/dev/null
  CLI transaction sign --tx-file "$WORK/drain.raw" \
    --signing-key-file "$USER_SKEY" --testnet-magic "$MAGIC" --out-file "$WORK/drain.signed"
  submit "$WORK/drain.signed" >/dev/null
  for _ in $(seq 1 60); do [ "$(vault_reward_balance)" = "0" ] && break; sleep 1; done
}

# Direct-deposit `amount` lovelace into the vault reward account from a chosen
# input, using Dijkstra's --direct-deposit. No consent from the account is
# required. `tag` names the work files (dep.raw/dep.signed by default).
direct_deposit_from() {
  local in="$1" amount="$2" tag="${3:-dep}" stake
  stake="$(cat "$VAULT_STAKE_FILE")"
  CLI transaction build --tx-in "$in" \
    --direct-deposit "$stake+$amount" \
    --change-address "$ATK_ADDR" --testnet-magic "$MAGIC" --out-file "$WORK/$tag.raw" >/dev/null
  CLI transaction sign --tx-file "$WORK/$tag.raw" \
    --signing-key-file "$ATK_SKEY" --testnet-magic "$MAGIC" --out-file "$WORK/$tag.signed"
  submit "$WORK/$tag.signed" >/dev/null
}

# Attacker deposits `amount` lovelace straight into the vault reward account,
# using Dijkstra's --direct-deposit. No consent from the account is required.
attacker_direct_deposit() {
  direct_deposit_from "$(biggest_utxo "$ATK_ADDR")" "$1" atk
}

# Split an address's largest UTxO into `n` equal pure-ADA outputs at the same
# address (plus change), so a stream of independent transactions can each
# spend their own input without contending for a single UTxO.
fan_out() {
  local addr="$1" skey="$2" n="$3" each="$4" in outs=() i
  in="$(biggest_utxo "$addr")"
  for i in $(seq 1 "$n"); do outs+=(--tx-out "$addr+$each"); done
  CLI transaction build --tx-in "$in" "${outs[@]}" \
    --change-address "$addr" --testnet-magic "$MAGIC" --out-file "$WORK/fanout.raw" >/dev/null
  CLI transaction sign --tx-file "$WORK/fanout.raw" \
    --signing-key-file "$skey" --testnet-magic "$MAGIC" --out-file "$WORK/fanout.signed"
  submit "$WORK/fanout.signed" >/dev/null
  wait_for_utxo_count "$addr" "$((n + 1))"
}

# Try the withdraw-0 batch spend of all vault UTxOs with a given withdrawal
# amount. Writes the built tx to $WORK/spend.tx.raw. Returns build/submit output
# on stdout; does NOT exit on failure (caller inspects).
try_withdraw_spend() {
  local wamount="$1" owner stake addr txin=() i
  owner="$(cat "$WORK/owner.hash")"
  stake="$(cat "$VAULT_STAKE_FILE")"
  addr="$(cat "$VAULT_ADDR_FILE")"
  mapfile -t __INS < <(utxo_json "$addr" | jq -r 'keys[]')
  for i in "${__INS[@]}"; do
    txin+=(--tx-in "$i" --tx-in-script-file "$VAULT_SCRIPT"
           --tx-in-inline-datum-present --tx-in-redeemer-value "$(unit_redeemer)")
  done
  local coll; coll="$(biggest_utxo "$USER_ADDR")"
  CLI transaction build \
    "${txin[@]}" --tx-in-collateral "$coll" \
    --withdrawal "$stake+$wamount" \
    --withdrawal-script-file "$VAULT_SCRIPT" \
    --withdrawal-redeemer-value "$(unit_redeemer)" \
    --required-signer-hash "$owner" \
    --change-address "$USER_ADDR" \
    --testnet-magic "$MAGIC" --out-file "$WORK/spend.tx.raw"
}
