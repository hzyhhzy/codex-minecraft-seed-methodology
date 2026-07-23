#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $0 <source-directory> [output-binary]" >&2
  exit 2
fi

source_dir=$(realpath -- "$1")
cuda_arch=${CUDA_ARCH:-sm_89}
scan_threads=${DOMINANT_SCAN_THREADS:-128}
skip_key_dedup=${DOMINANT_SKIP_KEY_DEDUP:-0}
lossy_stage1_cutoff=${DOMINANT_LOSSY_STAGE1_CUTOFF:-}
output=${2:-base3d_grid_scan_dominant_candidate_${cuda_arch}}
if [[ $output != /* ]]; then
  output="$PWD/$output"
fi

for file in base3d_grid_scan.cu base3d_dominant_threshold.cuh \
    base3d_grid_scan_dominant_candidate.cu; do
  [[ -f "$source_dir/$file" ]] || {
    echo "missing source: $source_dir/$file" >&2
    exit 2
  }
done
if [[ -n $lossy_stage1_cutoff ]]; then
  [[ -f "$source_dir/base3d_single_pair_threshold.cuh" ]] || {
    echo "missing source: $source_dir/base3d_single_pair_threshold.cuh" >&2
    exit 2
  }
fi

mkdir -p -- "$(dirname -- "$output")"
defines=("-DDOMINANT_SCAN_THREADS=$scan_threads")
if [[ $skip_key_dedup == 1 ]]; then
  defines+=("-DDOMINANT_SKIP_KEY_DEDUP=1")
fi
if [[ -n $lossy_stage1_cutoff ]]; then
  defines+=("-DDOMINANT_LOSSY_STAGE1_CUTOFF=$lossy_stage1_cutoff")
fi
nvcc -O3 -std=c++17 -arch="$cuda_arch" -Xptxas=-v "${defines[@]}" \
  -o "$output" "$source_dir/base3d_grid_scan_dominant_candidate.cu"
hash_files=(
  "$source_dir/base3d_grid_scan.cu"
  "$source_dir/base3d_dominant_threshold.cuh"
  "$source_dir/base3d_grid_scan_dominant_candidate.cu"
  "$output"
)
if [[ -f "$source_dir/base3d_single_pair_threshold.cuh" ]]; then
  hash_files+=("$source_dir/base3d_single_pair_threshold.cuh")
fi
sha256sum -- "${hash_files[@]}"
