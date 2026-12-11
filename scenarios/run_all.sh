#!/usr/bin/env bash
# Run the full demo end to end against the running Dijkstra devnet.
set -euo pipefail
cd "$(dirname "$0")/.."
scenarios/00_setup.sh 4
scenarios/01_happy_path.sh
scenarios/00_setup.sh 4          # re-lock after the happy path drained the vault
scenarios/02_dos_direct_deposit.sh
scenarios/03_recover_and_regrief.sh
scenarios/04_sustained_dos.sh    # stream of dust deposits vs adaptive retries
# --- defenses ---------------------------------------------------------------
scenarios/08_feedback_builder.sh             # rebuild with the node-reported balance
