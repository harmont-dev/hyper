#!/usr/bin/env bash
set -euo pipefail

out=${1:?usage: traces.sh <output-dir>}
mkdir -p "$out"
out=$(cd "$out" && pwd)

cd "$(dirname "$0")"

node_modules/.bin/quint run id_pool.qnt \
  --main id_pool_small \
  --step stepTransientRestart \
  --no-invariant \
  --mbt \
  --n-traces 200 \
  --max-samples 200 \
  --max-steps 30 \
  --out-itf "$out/id_pool_{seq}.itf.json"
