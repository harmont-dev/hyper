#!/usr/bin/env bash
set -euo pipefail

out=${1:?usage: traces.sh <output-dir>}
seed=${QUINT_SEED:-$RANDOM$RANDOM}
mkdir -p "$out"
out=$(cd "$out" && pwd)

cd "$(dirname "$0")"

rm -f "$out"/id_pool_*.itf.json

node_modules/.bin/quint run id_pool.qnt \
  --main id_pool_replay \
  --step stepTransientRestart \
  --no-invariant \
  --mbt \
  --n-traces 200 \
  --max-samples 200 \
  --max-steps 80 \
  --seed "$seed" \
  --verbosity 0 \
  --backend typescript \
  --out-itf "$out/id_pool_{seq}.itf.json"

echo "id_pool traces: QUINT_SEED=$seed"
