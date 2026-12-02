#!/usr/bin/env bash
# Mise AIIT bake-off RE-RUN — N models x 3 runs, with the FIXED outcome-based tests.
#
# Reference snapshot (branch `experiment/bakeoff-rerun-2026-06`, based on c5580cc, which
# carries all 3 AIIT fixes from PR #88). Kept for reference — not meant to be merged.
# Context and results: issue #4 (method + per-model comments) and PR #88 (re-run summary).
#
# ⚠️  The suite hammers the endpoint — don't start while other clients are using it.
# ⚠️  Pinned to the 30-test suite of this commit (the "Tests run: 30" grep and 30-minus-failures
#     math below). On a newer checkout, update TOTAL to the current AIIT test count.
#
# Usage:
#     export MISE_BAKEOFF_BASE=http://<llama-swap-host>:<port>/v1   # OpenAI-compatible, MUST include /v1
#     ./run-bakeoff.sh
#
# Prerequisites:
#   - application-local.properties (gitignored, project root) with an api-key line, an
#     uncommented `spring.ai.openai.base-url=` equal to $MISE_BAKEOFF_BASE, and an uncommented
#     `spring.ai.openai.chat.options.model=` line. The script rewrites ONLY the model line.
#   - An endpoint that serves every model in MODELS (e.g. llama-swap, which loads on demand)
#     and offers >=2 parallel slots — the ai-it profile runs 2 Failsafe forks.
#
# Output: per-run logs in $LOG_DIR (default /tmp), summary table in $RESULTS.

set -uo pipefail
cd "$(dirname "$0")"

BASE="${MISE_BAKEOFF_BASE:?set MISE_BAKEOFF_BASE to the OpenAI-compatible endpoint, including /v1}"
RUNS="${RUNS:-3}"
TOTAL=30               # AIIT test count at this commit
LOG_DIR="${LOG_DIR:-/tmp}"
RESULTS="$LOG_DIR/bakeoff-rerun-results.md"
PER_RUN_TIMEOUT=1200   # 20 min hard cap per suite run (exit 124 = hung)

# The 4 models of the original flakiness study (llama-swap model IDs on the test host):
MODELS=(
  "Qwen3.6-35B-A3B-UD-Q4_K_XL-128k-coding-paralel-2"   # A: 35B Q4, coding
  "Qwen3.6-35B-A3B-UD-Q5_K_XL-coding"                  # B: 35B Q5, coding
  "Qwen3.5-4B-UD-Q8_K_XL-32k-paralel-1"                # C: 4B Q8 (single slot)
  "Qwen3.6-35B-A3B-UD-Q4_K_XL-128k-paralel-2"          # D: 35B Q4, non-coding
)

echo "=== Pre-flight: $BASE/models ==="
avail=$(curl -s -m 15 "$BASE/models" | python3 -c "import sys,json; print('\n'.join(m['id'] for m in json.load(sys.stdin).get('data',[])))" 2>/dev/null)
if [ -z "$avail" ]; then echo "ABORT: endpoint unreachable / no model list."; exit 1; fi
for m in "${MODELS[@]}"; do
  echo "$avail" | grep -qxF "$m" || { echo "ABORT: model not available on endpoint: $m"; exit 1; }
done
echo "All ${#MODELS[@]} models present."

grep -qxF "spring.ai.openai.base-url=$BASE" application-local.properties \
  || { echo "ABORT: active base-url in application-local.properties is not $BASE."; exit 1; }

{
  echo "# Mise AIIT bake-off re-run (fixed tests) — started $(date)"
  echo "Commit: $(git rev-parse --short HEAD) | Runs/model: $RUNS"
  echo
  echo "| Model | Run | Verdict | Pass/$TOTAL | Failing test(s) |"
  echo "|---|---|---|---|---|"
} > "$RESULTS"

for MODEL in "${MODELS[@]}"; do
  echo "=================== MODEL: $MODEL ==================="
  # Set ONLY the active (uncommented) model line; base-url and commented lines untouched.
  sed -i -E "s|^spring\.ai\.openai\.chat\.options\.model=.*|spring.ai.openai.chat.options.model=$MODEL|" application-local.properties

  echo "Warming up (absorbs llama-swap model load)..."
  wcode=$(curl -s -m 300 -o /dev/null -w "%{http_code}" "$BASE/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"max_tokens\":8,\"messages\":[{\"role\":\"user\",\"content\":\"OK\"}]}")
  echo "  warmup HTTP $wcode"
  if [ "$wcode" != "200" ]; then
    echo "| $MODEL | - | WARMUP FAILED ($wcode) | - | model did not load |" >> "$RESULTS"
    echo "  WARMUP FAILED ($wcode) — skipping this model."
    continue
  fi

  for n in $(seq 1 "$RUNS"); do
    safe=$(echo "$MODEL" | tr -c 'A-Za-z0-9' '_')
    log="$LOG_DIR/bakeoff-${safe}-run${n}.log"
    echo "  run $n/$RUNS -> $log  ($(date +%H:%M:%S))"
    timeout "$PER_RUN_TIMEOUT" ./mvnw -Pai-it verify > "$log" 2>&1
    ec=$?
    verdict=$(grep -oE 'BUILD SUCCESS|BUILD FAILURE' "$log" | tail -1)
    [ "$ec" = "124" ] && verdict="HUNG(timeout)"
    totals=$(grep -E "Tests run: $TOTAL, Failures" "$log" | tail -1)
    fails=$(grep -E '^\[ERROR\]   [A-Za-z]+AIIT\.' "$log" \
            | sed -E 's/\[ERROR\]   ([A-Za-z]+AIIT\.[a-zA-Z_]+).*/\1/' | paste -sd'; ' -)
    passcount=$(echo "$totals" | sed -nE 's/.*Failures: ([0-9]+), Errors: ([0-9]+).*/\1 \2/p' | awk -v t="$TOTAL" '{print t-$1-$2}')
    echo "| $MODEL | $n | ${verdict:-?} | ${passcount:-?}/$TOTAL | ${fails:-clean} |" >> "$RESULTS"
    echo "    -> ${verdict:-?}  ${passcount:-?}/$TOTAL  failing: ${fails:-clean}"
  done
done

{
  echo
  echo "Finished $(date). Per-run logs: $LOG_DIR/bakeoff-*.log"
} >> "$RESULTS"

echo
echo "=================== SUMMARY ($RESULTS) ==================="
cat "$RESULTS"
