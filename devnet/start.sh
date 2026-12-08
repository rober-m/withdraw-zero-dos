#!/usr/bin/env bash
# Start a single-pool local devnet that is in the Dijkstra era (protocol version 12) from epoch 0.
#
#   devnet/start.sh            # fresh devnet (wipes devnet/env: new keys, new chain)
#
# Uses the cardano-node 11.2.1 release binaries in .bin/node-11.2.1 (fetched by devnet/fetch-node.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/.bin/node-11.2.1/bin"
ENV_DIR="$ROOT/devnet/env"

export CARDANO_CLI="$BIN/cardano-cli" CARDANO_NODE="$BIN/cardano-node" PATH="$BIN:$PATH"

EPOCH_LENGTH="${EPOCH_LENGTH:-200}"   # slots
SLOT_LENGTH="${SLOT_LENGTH:-0.1}"     # seconds
ACTIVE_SLOTS="${ACTIVE_SLOTS:-0.1}"

rm -rf "$ENV_DIR"
{
  cardano-testnet create-env \
    --num-pool-nodes 1 \
    --testnet-magic 42 \
    --epoch-length "$EPOCH_LENGTH" \
    --slot-length "$SLOT_LENGTH" \
    --active-slots-coeff "$ACTIVE_SLOTS" \
    --output "$ENV_DIR" >/dev/null

  cd "$ENV_DIR"

  # 1. Enable the experimental Dijkstra era and fork into it at epoch 0.
  jq '.Configuration.Testing += {
        "ExperimentalHardForksEnabled": true,
        "TestDijkstraHardForkAtEpoch": 0
      }' configuration.yaml > configuration.tmp && mv configuration.tmp configuration.yaml

  # 2. Start at protocol version 12 (Dijkstra) so ledger rules and Plutus semantics match.
  jq '.protocolParams.protocolVersion = {"major": 12, "minor": 0}' \
    shelley-genesis.json > shelley.tmp && mv shelley.tmp shelley-genesis.json

  # 3. Refresh genesis hashes (cardano-testnet also does this on start, but keep the env self-consistent).
  for era in Shelley Alonzo Conway Dijkstra; do
    f="$(echo "$era" | tr '[:upper:]' '[:lower:]')-genesis.json"
    h="$(cardano-cli hash genesis-file --genesis "$f")"
    jq --arg k "${era}GenesisHash" --arg h "$h" '
      if .Configuration.Protocol[$k] then .Configuration.Protocol[$k] = $h
      else .Configuration.Testing[$k] = $h end' configuration.yaml > c.tmp && mv c.tmp configuration.yaml
  done
  cd "$ROOT"
}

exec cardano-testnet cardano --node-env "$ENV_DIR"
