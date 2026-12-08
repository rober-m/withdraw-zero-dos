#!/usr/bin/env bash
# Scenario 1 — the withdraw-0 trick working as intended.
#
# Spend EVERY vault UTxO in a single transaction. The heavy policy (owner
# signature) runs once in the `withdraw` handler; each `spend` only checks that
# the withdrawal is present. The withdrawal amount is 0 — and that is valid
# because the reward-account balance is exactly 0 (legacy/exact-drain rule).
source "$(dirname "$0")/lib.sh"

VAULT_ADDR="$(cat "$VAULT_ADDR_FILE")"
VAULT_STAKE="$(cat "$VAULT_STAKE_FILE")"
OWNER="$(cat "$WORK/owner.hash")"

hr "Vault UTxOs to batch-spend"
mapfile -t INS < <(utxo_json "$VAULT_ADDR" | jq -r 'keys[]')
[ "${#INS[@]}" -gt 0 ] || { echo "no vault UTxOs; run 00_setup.sh first"; exit 1; }
printf '  %s\n' "${INS[@]}"
echo "reward-account balance: $(vault_reward_balance) lovelace (withdraw-0 requires this to be 0)"

TXIN_ARGS=()
for i in "${INS[@]}"; do
  TXIN_ARGS+=(--tx-in "$i" --tx-in-script-file "$VAULT_SCRIPT"
              --tx-in-inline-datum-present --tx-in-redeemer-value "$(unit_redeemer)")
done

COLL="$(biggest_utxo "$USER_ADDR")"

hr "Build + submit: 1 withdrawal (amount 0) authorises all ${#INS[@]} inputs"
CLI transaction build \
  "${TXIN_ARGS[@]}" \
  --tx-in-collateral "$COLL" \
  --withdrawal "$VAULT_STAKE+0" \
  --withdrawal-script-file "$VAULT_SCRIPT" \
  --withdrawal-redeemer-value "$(unit_redeemer)" \
  --required-signer-hash "$OWNER" \
  --change-address "$USER_ADDR" \
  --testnet-magic "$MAGIC" --out-file "$WORK/spend.tx.raw"
CLI transaction sign --tx-file "$WORK/spend.tx.raw" \
  --signing-key-file "$USER_SKEY" --testnet-magic "$MAGIC" --out-file "$WORK/spend.tx.signed"
submit "$WORK/spend.tx.signed"

echo "waiting for the vault to drain..."
for _ in $(seq 1 60); do
  [ "$(utxo_json "$VAULT_ADDR" | jq 'length')" = "0" ] && break
  sleep 1
done
hr "Result"
n="$(utxo_json "$VAULT_ADDR" | jq 'length')"
echo "vault UTxOs remaining: $n"
[ "$n" = "0" ] && echo "SUCCESS: all inputs unlocked by one amount-0 withdrawal." || echo "unexpected: vault not drained"
