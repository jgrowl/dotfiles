#!/usr/bin/env bash
# Run every test suite (Glimmer / CodeCompanion, desktop config) and print one
# summary.
#
#   scripts/tests/run-all.sh          run all suites
#   scripts/tests/run-all.sh --keep   keep each suite's full output
#
# Each suite's exit status is captured directly. No suite makes model
# requests; the live suites use real Neovim with a temporary overlay of
# the source config. Exit status is non-zero if any suite fails.
set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
keep=0
[[ "${1:-}" == "--keep" ]] && keep=1

logs="$(mktemp -d)"
cleanup() { ((keep)) && echo "outputs kept in $logs" || rm -rf "$logs"; }
trap cleanup EXIT

# suite directory : pattern for the summary lines worth showing
suites=(
  "glimmer-policy:^(ok |FAIL|RESULT)|checks, |failures$"
  "glimmer-stats:^(ASSERTIONS|---|FAIL|RESULT)"
  "codecompanion-parser:^FAIL|^== [0-9]+ checks"
  "glimmer-eval:^(FAIL|RESULT)"
  "glimmer-rules:^(FAIL|RESULT)|passed, "
  "glimmer-nav-live:^(FAIL|RESULT)|passed, "
  "desktop-config:^(FAIL|RESULT)"
)

failed=()
start=$SECONDS

for entry in "${suites[@]}"; do
  name="${entry%%:*}"
  pattern="${entry#*:}"
  log="$logs/$name.txt"
  t0=$SECONDS
  bash "$here/$name/run.sh" > "$log" 2>&1
  rc=$?
  printf '== %-22s exit %d  (%ds)\n' "$name" "$rc" "$((SECONDS - t0))"
  # Tripwires print one "ok" line each; summarize them as a count.
  if [[ "$name" == glimmer-policy ]]; then
    printf '   %d upgrade tripwires ok\n' "$(grep -c '^ok ' "$log")"
    pattern="^(FAIL|RESULT)|checks, |failures$|assertions passed"
  fi
  grep -E "$pattern" "$log" | sed 's/^/   /'
  ((rc != 0)) && failed+=("$name")
done

echo
if ((${#failed[@]})); then
  echo "FAILED: ${failed[*]} ($((SECONDS - start))s). Rerun with --keep and read the logs."
  exit 1
fi
echo "ALL SUITES PASSED ($((SECONDS - start))s)"
