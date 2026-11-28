#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

quint() { node_modules/.bin/quint "$@"; }

holds() {
  [ $# -ge 2 ] || {
    echo "usage: holds spec main [flag...]" >&2
    return 2
  }
  local spec=$1 main=$2
  shift 2
  echo "holds: $main $*"
  quint compile "$spec" --main "$main" --target json "$@" >"$log"
  grep -q '"name":"q::inv"' "$log" || {
    echo "$main checks no invariant" >&2
    return 1
  }
  quint verify "$spec" --main "$main" --backend tlc "$@" >"$log" 2>&1 || {
    cat "$log" >&2
    return 1
  }
  grep "distinct states found" "$log"
}

violates() {
  [ $# -ge 3 ] || {
    echo "usage: violates spec main invariant [flag...]" >&2
    return 2
  }
  local spec=$1 main=$2 invariant=$3
  shift 3
  echo "violates: $main $invariant $*"
  if quint verify "$spec" --main "$main" --backend tlc --invariant "$invariant" "$@" >"$log" 2>&1; then
    echo "$main no longer violates $invariant: move it to a holds line" >&2
    return 1
  fi
  grep -q "Invariant q_inv is violated" "$log" || {
    cat "$log" >&2
    return 1
  }
}

log=$(mktemp)
trap 'rm -f "$log"' EXIT

for spec in *.qnt; do
  quint typecheck "$spec"
done

holds id_pool.qnt id_pool_small

violates id_pool.qnt id_pool_small freedUnused --step stepTransientRestart
violates id_pool.qnt id_pool_small idExclusive --step stepPoolRestart

holds placement.qnt placement_reliable
holds placement.qnt placement_lossy

violates placement.qnt placement_reliable runningWithinCapacity
violates placement.qnt placement_lossy unreachableLeavesNothingAdmitted
violates placement.qnt placement_hard_crash admittedWithinCapacity
violates placement.qnt placement_vm_respawn admittedWithinCapacity
violates placement.qnt placement_retrying placedAtMostOnce
violates placement.qnt placement_trusting reservationsWithinCapacity

holds image_store.qnt image_store_leased
holds image_store.qnt image_store_recreate
holds image_store.qnt image_store_fork_vs_delete

violates image_store.qnt image_store_as_built mountedChainsPresent
violates image_store.qnt image_store_unfenced mountedChainsPresent
violates image_store.qnt image_store_failed_drop layersHaveFiles
violates image_store.qnt image_store_shared_delta layersHaveFiles
