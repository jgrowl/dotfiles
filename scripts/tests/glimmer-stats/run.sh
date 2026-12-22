#!/usr/bin/env bash
# Regression tests for the Glimmer request statistics integration.
#
#   scripts/tests/glimmer-stats/run.sh            run all suites
#   scripts/tests/glimmer-stats/run.sh --keep     keep output files
#
# Suites:
#   1. Store suite: config.glimmer_stats (synthetic data only).
#   2. Instrumentation suite: config.glimmer_instrumentation
#      (simulated transport only; no provider contact).
#   3. Integration proof: the real installed CodeCompanion with the
#      production inst.request_handler, transport mocked at Curl.post.
#   4. Source config suite: the actual source-tree
#      lua/plugins/codecompanion.lua spec (init + config), mocked
#      transport only.
#
# Makes no model requests, writes nothing outside a temp directory,
# and modifies no repository or installed-plugin files. Each suite
# runs with a 60-second timeout and its exit status is checked
# directly (no pipelines that could mask failures).
set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd -- "$here/../.." && pwd)"
keep=0
[[ "${1:-}" == "--keep" ]] && keep=1

tmp="$(mktemp -d)"
cleanup() { ((keep)) && echo "outputs kept in $tmp" || rm -rf "$tmp"; }
trap cleanup EXIT

status=0

run_suite() { # name, script
  local name="$1" script="$2" out="$tmp/$1.txt" rc
  echo "== $name"
  timeout 60 nvim --headless --clean -l "$script" > "$out" 2>&1
  rc=$?
  if ((rc == 124)); then
    echo "FAIL  $name (timed out after 60s)"
    status=1
    return
  fi
  if ((rc != 0)); then
    echo "FAIL  $name (nvim exit status $rc)"
    grep -E '^FAIL|E5113|error' "$out" | head -n 20
    status=1
    return
  fi
  grep -E '^--- |ASSERTIONS:' "$out" || true
}

cd "$repo" || exit 1
run_suite glimmer-stats "$here/glimmer_stats_test.lua"
run_suite glimmer-instrumentation "$here/glimmer_instrumentation_test.lua"
run_suite glimmer-integration-proof "$here/glimmer_integration_proof.lua"
run_suite source-config "$here/source_config_test.lua"

if ((status)); then
  echo "RESULT: FAILED"
else
  echo "RESULT: all passed"
fi
exit "$status"
