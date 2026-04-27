#!/usr/bin/env bash
# Synthetic source-tree generator for the nx glob-outputs reproducer.
#
# Creates a deterministic forest of small `.ts` files under ./seed/ to inflate
# the workspace file count. The bug being demonstrated scales with the total
# number of files nx walks during `expand_outputs`, so the more files the
# clearer the signal.
#
# Usage:
#   bash scripts/generate-seed.sh
#   SEED_FILES=200000 bash scripts/generate-seed.sh
#   SEED_FILES=50000 SEED_FILE_SIZE_KB=4 bash scripts/generate-seed.sh
#
# Knobs (env vars):
#   SEED_FILES        Total .ts files to generate (default 50000).
#   SEED_FILE_SIZE_KB If >0, pad each file to ~that size with junk content.
#                     Default 0 keeps files tiny (~20 bytes).
#
# Idempotent: if seed/ already contains exactly SEED_FILES files, the script
# is a no-op. Otherwise it wipes seed/ and rebuilds.

set -euo pipefail

SEED_FILES="${SEED_FILES:-50000}"
SEED_FILE_SIZE_KB="${SEED_FILE_SIZE_KB:-0}"

cd "$(dirname "$0")/.."
ROOT="$(pwd)/seed"

# Layout: PARTITIONS × SUBDIRS × FILES_PER_DIR ≈ SEED_FILES.
# We fix PARTITIONS=10, SUBDIRS=100 (1000 leaf dirs) and derive
# FILES_PER_DIR so the total lands on the requested file count.
PARTITIONS=10
SUBDIRS=100
LEAF_DIRS=$((PARTITIONS * SUBDIRS))
FILES_PER_DIR=$(( (SEED_FILES + LEAF_DIRS - 1) / LEAF_DIRS ))
if [ "$FILES_PER_DIR" -lt 1 ]; then
  FILES_PER_DIR=1
fi
ACTUAL_FILES=$((PARTITIONS * SUBDIRS * FILES_PER_DIR))

if [ -d "$ROOT" ]; then
  EXISTING=$(find "$ROOT" -type f -name '*.ts' | wc -l | tr -d ' ')
  if [ "$EXISTING" = "$ACTUAL_FILES" ]; then
    echo "seed/ already has $EXISTING files — skipping regeneration."
    exit 0
  fi
  echo "seed/ has $EXISTING files, want $ACTUAL_FILES — rebuilding."
  rm -rf "$ROOT"
fi

mkdir -p "$ROOT"

echo "Generating $ACTUAL_FILES files (${PARTITIONS} partitions × ${SUBDIRS} subdirs × ${FILES_PER_DIR} files)..."
if [ "$SEED_FILE_SIZE_KB" -gt 0 ]; then
  echo "Padding each file to ~${SEED_FILE_SIZE_KB} KB."
fi

# Build the padding payload once if requested. We embed it as a string literal
# inside a `.ts` file so the file remains valid TypeScript.
PAD_LINE=""
if [ "$SEED_FILE_SIZE_KB" -gt 0 ]; then
  TARGET_BYTES=$((SEED_FILE_SIZE_KB * 1024))
  # 64-char chunk; repeat to reach the byte target.
  CHUNK="abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789xyz"
  REPS=$(( (TARGET_BYTES / ${#CHUNK}) + 1 ))
  PAD_BODY=""
  i=0
  while [ "$i" -lt "$REPS" ]; do
    PAD_BODY="${PAD_BODY}${CHUNK}"
    i=$((i + 1))
  done
  PAD_LINE="export const pad = \"${PAD_BODY}\""
fi

START=$(date +%s)
TOTAL=0

for p in $(seq 1 "$PARTITIONS"); do
  for s in $(seq 1 "$SUBDIRS"); do
    SDIR=$(printf "%s/p%d/sub%02d" "$ROOT" "$p" "$s")
    mkdir -p "$SDIR"
    # Write all files in this subdir in one perl pass — way faster than a
    # bash loop calling `printf > file` once per file.
    perl - "$SDIR" "$FILES_PER_DIR" "$TOTAL" "$PAD_LINE" <<'PERL'
my ($sdir, $files, $base, $pad) = @ARGV;
for (my $f = 1; $f <= $files; $f++) {
  my $idx = $base + $f - 1;
  my $path = sprintf("%s/file%03d.ts", $sdir, $f);
  open(my $fh, '>', $path) or die "open $path: $!";
  print $fh "export const v = $idx\n";
  print $fh "$pad\n" if length($pad);
  close($fh);
}
PERL
    TOTAL=$((TOTAL + FILES_PER_DIR))
  done
done

END=$(date +%s)
ELAPSED=$((END - START))
SIZE=$(du -sh "$ROOT" | awk '{print $1}')
echo "Wrote $TOTAL files (${SIZE}) in ${ELAPSED}s to $ROOT"
