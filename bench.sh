#!/usr/bin/env bash
# Benchmark for nx glob-outputs perf bug.
#
# Two equivalent targets only differ in their `outputs` entry:
#   - prebuild:concrete -> "src/generated/file.ts"   (concrete path)
#   - prebuild:glob     -> "src/generated/*"         (glob)
#
# Both write the same file. Both have cache: true. Both depend only on
# packages/repro/src/index.ts. We dirty that file before each iteration to
# force a fresh cache write, then measure:
#
#   1) `nx run` wall time (whole-CLI signal — nx startup dominates)
#   2) Direct `expandOutputs(...)` cost via probe.js (the actual hot path
#      called by NxCache.put — this is the cleanest signal)
#
# Knobs (env vars):
#   ITERS              Iterations of the full `nx run` measurement (default 5).
#   SEED_FILES         Synthetic seed file count (default 50000).
#                      Bump this to amplify the bug.
#   SEED_FILE_SIZE_KB  If >0, pad each seed file to ~that size (default 0,
#                      i.e. tiny ~20-byte files). The bug scales with file
#                      *count*, not size, but bigger files surface
#                      cold-cache / disk-bound regimes.

set -euo pipefail

cd "$(dirname "$0")"

ITERS="${ITERS:-5}"
REPRO="@org/repro"
INDEX_FILE="packages/repro/src/index.ts"

if [ ! -d node_modules ]; then
  echo "node_modules missing — run 'pnpm install' first." >&2
  exit 1
fi

# Generate the seed if missing or empty. Idempotent — skips if already sized.
if [ ! -d seed ] || [ -z "$(find seed -type f -name '*.ts' 2>/dev/null | head -1)" ]; then
  bash scripts/generate-seed.sh
else
  # Still call the generator: it self-checks and bails fast if already sized.
  bash scripts/generate-seed.sh
fi

SEED_COUNT=$(find seed -type f -name '*.ts' | wc -l | tr -d ' ')
SEED_SIZE=$(du -sh seed | awk '{print $1}')

echo "==============================================="
echo "nx glob-outputs reproducer"
echo "  nx version : $(node -p 'require("nx/package.json").version')"
echo "  seed files : $SEED_COUNT"
echo "  seed size  : $SEED_SIZE"
echo "  iterations : $ITERS"
echo "==============================================="
echo

dirty_input() {
  printf '// %s\n' "$(date +%s%N)" >> "$INDEX_FILE"
}

run_one() {
  local target="$1"
  dirty_input
  local t0 t1
  t0=$(node -e 'process.stdout.write(String(process.hrtime.bigint()))')
  NX_DAEMON=false pnpm exec nx run "$REPRO:$target" >/dev/null 2>&1
  t1=$(node -e 'process.stdout.write(String(process.hrtime.bigint()))')
  node -e "process.stdout.write(((${t1}n - ${t0}n) / 1000000n).toString())"
}

echo "--- 1. Full \`nx run\` wall time -----------------"
echo "(nx startup dominates here; the per-iteration delta surfaces in part 2)"
echo

declare -a CONCRETE_RUN GLOB_RUN

# Prime caches once so first-run setup cost doesn't pollute iter 1.
echo "priming..."
NX_DAEMON=false pnpm exec nx run "$REPRO:prebuild:concrete" >/dev/null 2>&1 || true
NX_DAEMON=false pnpm exec nx run "$REPRO:prebuild:glob" >/dev/null 2>&1 || true

for i in $(seq 1 "$ITERS"); do
  ms=$(run_one prebuild:concrete)
  CONCRETE_RUN[$i]=$ms
  printf "  concrete iter %d: %4d ms\n" "$i" "$ms"
done
for i in $(seq 1 "$ITERS"); do
  ms=$(run_one prebuild:glob)
  GLOB_RUN[$i]=$ms
  printf "  glob     iter %d: %4d ms\n" "$i" "$ms"
done

echo
echo "--- 2. Direct expandOutputs() cost --------------"
echo "(this is the hot path called inside NxCache.put after every cached task)"
echo

node probe.js

echo
echo "--- Summary -----------------------------------"
mean() {
  local sum=0 n=0
  for v in "$@"; do sum=$((sum + v)); n=$((n + 1)); done
  echo $((sum / n))
}

CONCRETE_MEAN=$(mean "${CONCRETE_RUN[@]}")
GLOB_MEAN=$(mean "${GLOB_RUN[@]}")
echo "  full \`nx run\`  concrete mean = ${CONCRETE_MEAN} ms"
echo "  full \`nx run\`  glob     mean = ${GLOB_MEAN} ms"
echo
echo "  See part 2 above for the isolated expandOutputs() numbers — that is the"
echo "  signal you should report. The full-run numbers are noisy because nx"
echo "  startup costs ~1.3 s on every invocation."
