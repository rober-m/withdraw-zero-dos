#!/usr/bin/env bash
# Fetch and verify the cardano-node 11.2.1 release binaries into .bin/node-11.2.1.
# These Linux release binaries run as-is (no Nix wrapper needed).
set -euo pipefail

VER="11.2.1"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$ROOT/.bin/node-$VER"
DL="$ROOT/.bin/dl"
TARBALL="cardano-node-$VER-linux-amd64.tar.gz"

[ -x "$DEST/bin/cardano-node" ] && { echo "already present: $DEST"; exit 0; }

mkdir -p "$DL" "$DEST"
cd "$DL"
gh release download "$VER" -R IntersectMBO/cardano-node \
  -p "$TARBALL" -p "cardano-node-$VER-sha256sums.txt" --clobber
grep "linux-amd64" "cardano-node-$VER-sha256sums.txt" | sha256sum -c -
tar -xzf "$TARBALL" -C "$DEST"
"$DEST/bin/cardano-node" --version
