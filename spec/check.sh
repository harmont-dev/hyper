#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

quint() { npx --no-install quint "$@"; }

holds() {
  local spec=$1 main=$2
  shift 2
  echo "holds: $main $*"
  quint verify "$spec" --main "$main" --backend tlc "$@" >"$log" 2>&1 || {
    cat "$log" >&2
    return 1
  }
}

violates() {
  local spec=$1 main=$2 invariant=$3
  shift 3
  echo "violates: $main $invariant $*"
  if quint verify "$spec" --main "$main" --backend tlc --invariant "$invariant" "$@" >"$log" 2>&1; then
    echo "$main no longer violates $invariant: move it to a holds line" >&2
    return 1
  fi
  grep -q "found a counterexample" "$log" || {
    cat "$log" >&2
    return 1
  }
}

log=$(mktemp)
trap 'rm -f "$log"' EXIT

for spec in *.qnt; do
  quint typecheck "$spec"
done
