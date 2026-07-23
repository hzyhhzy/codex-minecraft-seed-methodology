#!/usr/bin/env bash
set -euo pipefail

root=/root/autodl-tmp/mc_seed_record_search
ab="$root/experiments/fast-finalizer-ab-20260723"
source_campaign="$ab/input-snapshot"
new="$ab/scratch-new"
bad="$ab/scratch-bad-header"
fast="$ab/staging/fast_finalize_campaign.py"
python=/root/miniconda3/bin/python
refiner_sha=42201291a47ab956f16f5253b550309a9cc80d7894813065760151aba0df54b7
refiner_argv='tile-refine-batch MANIFEST 64 0.92 32 4 1.17 0 1000000'

case "$ab:$new:$bad" in
  "$root"/experiments/fast-finalizer-ab-20260723:*) ;;
  *) exit 2 ;;
esac
[[ -s "$source_campaign/manifest.csv" && -s "$source_campaign/h52-counts.csv" ]]
[[ $(find "$source_campaign" -maxdepth 1 -type f -name 'seed-*-h48.h52bin' | wc -l) -eq 4367 ]]
[[ ! -e "$bad" ]]

mkdir -p "$ab/oracle"
sha256sum \
  "$source_campaign/manifest.csv" \
  "$source_campaign/h52-counts.csv" \
  "$source_campaign/campaign-summary.txt" \
  "$source_campaign/producer-policy.txt" \
  > "$ab/oracle/sha256.txt"
if [[ ! -e "$new" ]]; then cp -a --reflink=auto -- "$source_campaign" "$new"; fi
[[ $(find "$new" -maxdepth 1 -type f -name 'seed-*-h48.h52bin' | wc -l) -eq 4367 ]]
rm -f -- "$new/manifest.csv" "$new/h52-counts.csv" \
  "$new/campaign-summary.txt" "$new/producer-policy.txt" \
  "$new/ready-for-official" "$new/official-verified.done"

started=$(date +%s%N)
"$python" "$fast" "$new" \
  --policy highest-terrain-5m-n10-250k-v1 \
  --start-seed 1000040000000 --raw-seeds 5000000 \
  --expected-selected 4367 --refiner-format record060-t092-v1 \
  --refiner-sha256 "$refiner_sha" --refiner-argv "$refiner_argv" \
  > "$ab/new.stdout.log" 2> "$ab/new.stderr.log"
finished=$(date +%s%N)
printf 'wall_ms=%s\n' "$(((finished-started)/1000000))" > "$ab/new-speed.txt"

for file in manifest.csv h52-counts.csv campaign-summary.txt producer-policy.txt; do
  cmp -s "$source_campaign/$file" "$new/$file"
done
sha256sum "$new/manifest.csv" "$new/h52-counts.csv" \
  "$new/campaign-summary.txt" "$new/producer-policy.txt" \
  > "$ab/new-sha256.txt"

cp -a --reflink=auto -- "$new" "$bad"
bad_file=$(find "$bad" -maxdepth 1 -type f -name 'seed-*-h48.h52bin' -print -quit)
case "$bad_file" in "$bad"/seed-*-h48.h52bin) ;; *) exit 3 ;; esac
printf 'BAD!' | dd of="$bad_file" bs=1 count=4 conv=notrunc status=none
rm -f -- "$bad/manifest.csv" "$bad/h52-counts.csv" \
  "$bad/campaign-summary.txt" "$bad/producer-policy.txt" \
  "$bad/ready-for-official" "$bad/official-verified.done"
if "$python" "$fast" "$bad" \
  --policy highest-terrain-5m-n10-250k-v1 \
  --start-seed 1000040000000 --raw-seeds 5000000 \
  --expected-selected 4367 --refiner-format record060-t092-v1 \
  --refiner-sha256 "$refiner_sha" --refiner-argv "$refiner_argv" \
  > "$ab/bad.stdout.log" 2> "$ab/bad.stderr.log"; then
  echo 'bad-header canary unexpectedly succeeded' >&2
  exit 4
fi
[[ ! -e "$bad/ready-for-official" ]]
printf 'bad_header_fail_closed=yes\n' > "$ab/bad-canary.txt"
