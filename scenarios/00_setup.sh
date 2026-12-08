#!/usr/bin/env bash
# Scenario 0 — derive the vault, register its reward account, lock N UTxOs.
#
#   scenarios/00_setup.sh [N]    # N = how many vault UTxOs to lock (default 4)
source "$(dirname "$0")/lib.sh"

N="${1:-4}"
LOCK_EACH=5000000           # 5 ADA per vault UTxO
DEPOSIT=400000              # stakeAddressDeposit from protocol params

hr "Build the vault script, payment address and reward (stake) address"
# One compiled script serves both the spend (payment) and withdraw (stake) roles.
(cd "$ROOT/protocol" && aiken build >/dev/null && aiken blueprint convert -v vault) > "$VAULT_SCRIPT"
CLI address build --payment-script-file "$VAULT_SCRIPT" --testnet-magic "$MAGIC" --out-file "$VAULT_ADDR_FILE"
CLI stake-address build --stake-script-file "$VAULT_SCRIPT" --testnet-magic "$MAGIC" --out-file "$VAULT_STAKE_FILE"
VAULT_ADDR="$(cat "$VAULT_ADDR_FILE")"
VAULT_STAKE="$(cat "$VAULT_STAKE_FILE")"
OWNER="$(owner_keyhash)"
echo "vault payment addr : $VAULT_ADDR"
echo "vault reward  addr : $VAULT_STAKE"
echo "owner key hash     : $OWNER"
echo "$OWNER" > "$WORK/owner.hash"

hr "Register the vault's reward account (needed for any withdrawal to be valid)"
# Registering a *script* stake credential only requires paying the deposit;
# the script itself is not run for registration.
if [ "$(vault_reward_balance)" = "null" ] || ! CLI query stake-address-info --address "$VAULT_STAKE" --testnet-magic "$MAGIC" --output-json | jq -e '.[0]' >/dev/null 2>&1; then
  CLI stake-address registration-certificate \
    --stake-script-file "$VAULT_SCRIPT" --key-reg-deposit-amt "$DEPOSIT" \
    --out-file "$WORK/vault-reg.cert"

  IN="$(biggest_utxo "$USER_ADDR")"
  COLL="$(biggest_utxo "$USER_ADDR")"   # same wallet provides collateral for the script witness
  CLI transaction build \
    --tx-in "$IN" \
    --tx-in-collateral "$COLL" \
    --certificate-file "$WORK/vault-reg.cert" \
    --certificate-script-file "$VAULT_SCRIPT" \
    --certificate-redeemer-value "$(unit_redeemer)" \
    --change-address "$USER_ADDR" \
    --testnet-magic "$MAGIC" --out-file "$WORK/reg.tx.raw"
  CLI transaction sign --tx-file "$WORK/reg.tx.raw" \
    --signing-key-file "$USER_SKEY" --testnet-magic "$MAGIC" --out-file "$WORK/reg.tx.signed"
  submit "$WORK/reg.tx.signed"
  echo "registration submitted; waiting for it to settle..."
  for _ in $(seq 1 60); do
    CLI query stake-address-info --address "$VAULT_STAKE" --testnet-magic "$MAGIC" --output-json \
      | jq -e '.[0]' >/dev/null 2>&1 && break
    sleep 1
  done
fi
echo "reward account registered; balance = $(vault_reward_balance) lovelace"

# A clean withdraw-0 demo needs the reward balance to start at 0. Drain any dust
# left by an earlier DoS run.
if [ "$(vault_reward_balance)" != "0" ] && [ "$(vault_reward_balance)" != "null" ]; then
  echo "draining $(vault_reward_balance) lovelace of leftover dust from the reward account..."
  drain_reward
  echo "reward-account balance now: $(vault_reward_balance) lovelace"
fi

hr "Lock $N vault UTxOs (each $LOCK_EACH lovelace, datum.owner = $OWNER)"
DATUM="$WORK/datum.json"
vault_datum "$OWNER" > "$DATUM"

IN="$(biggest_utxo "$USER_ADDR")"
OUTS=()
for _ in $(seq 1 "$N"); do
  OUTS+=(--tx-out "$VAULT_ADDR+$LOCK_EACH" --tx-out-inline-datum-file "$DATUM")
done
CLI transaction build \
  --tx-in "$IN" \
  "${OUTS[@]}" \
  --change-address "$USER_ADDR" \
  --testnet-magic "$MAGIC" --out-file "$WORK/lock.tx.raw"
CLI transaction sign --tx-file "$WORK/lock.tx.raw" \
  --signing-key-file "$USER_SKEY" --testnet-magic "$MAGIC" --out-file "$WORK/lock.tx.signed"
submit "$WORK/lock.tx.signed"

echo "waiting for $N vault UTxOs to appear..."
wait_for_utxo_count "$VAULT_ADDR" "$N"
hr "Vault state"
utxo_json "$VAULT_ADDR" | jq -r 'to_entries[] | "\(.key)  \(.value.value.lovelace) lovelace"'
echo "reward-account balance: $(vault_reward_balance) lovelace"
