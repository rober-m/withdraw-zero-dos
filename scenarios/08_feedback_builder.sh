#!/usr/bin/env bash
# Scenario 8 — tier-1 builder hardening: learn the live balance from the
# node's own rejection.
#
# When an unlock is rejected with WithdrawalAmountsInexactInLegacyMode, the
# error carries `expected: Coin N` — the balance in the node's MEMPOOL state,
# i.e. including deposits that have not reached a block yet. A builder that
# rebuilds with N (instead of re-querying the tip, which still shows the old
# balance) closes the "pending deposit" gap without any mempool client.
#
# Here: the attacker deposits, and the victim submits immediately, before the
# deposit is in a block. The tip-reading victim would keep using the stale
# balance; the feedback victim succeeds on its second submission.
source "$(dirname "$0")/lib.sh"

A="$(cat "$VAULT_ADDR_FILE")"
[ "$(utxo_json "$A" | jq length)" -gt 0 ] || lock_vault 4 >/dev/null

TIP_BAL="$(vault_reward_balance)"
hr "Attacker deposits 7 lovelace; victim builds from the tip balance ($TIP_BAL) right away"
direct_deposit_from "$(biggest_utxo "$ATK_ADDR")" 7 fb-atk
try_withdraw_spend "$TIP_BAL" >/dev/null 2>&1
CLI transaction sign --tx-file "$WORK/spend.tx.raw" --signing-key-file "$USER_SKEY" \
  --testnet-magic "$MAGIC" --out-file "$WORK/spend.tx.signed"
echo "tip balance when the victim re-reads: $(vault_reward_balance)  (deposit still pending: $([ "$(vault_reward_balance)" = "$TIP_BAL" ] && echo yes || echo no))"
out="$(submit "$WORK/spend.tx.signed" 2>&1 || true)"
EXPECTED="$(printf '%s' "$out" | grep -oE 'expected: Coin [0-9]+' | head -1 | grep -oE '[0-9]+$' || true)"
if [ -n "$EXPECTED" ]; then
  echo "rejected: WithdrawalAmountsInexactInLegacyMode, node says expected = $EXPECTED"
else
  echo "first submit was not rejected as inexact (deposit may have landed first): ${out:0:200}"
  EXPECTED="$(vault_reward_balance)"
fi

hr "Feedback builder: rebuild with expected = $EXPECTED and resubmit immediately"
try_withdraw_spend "$EXPECTED" >/dev/null 2>&1
CLI transaction sign --tx-file "$WORK/spend.tx.raw" --signing-key-file "$USER_SKEY" \
  --testnet-magic "$MAGIC" --out-file "$WORK/spend.tx.signed"
out="$(submit "$WORK/spend.tx.signed" 2>&1 || true)"
for _ in $(seq 1 30); do [ "$(utxo_json "$A" | jq length)" = 0 ] && break; sleep 1; done
if [ "$(utxo_json "$A" | jq length)" = 0 ]; then
  echo "PASS — unlocked on the 2nd submission, using the balance learned from the rejection"
else
  echo "FAIL — ${out:0:300}"; exit 1
fi
