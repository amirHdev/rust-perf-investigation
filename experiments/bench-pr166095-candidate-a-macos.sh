#!/usr/bin/env bash
# Paired macOS ARM64 check-only timing experiment for rust-lang/rust#166095.
# This is a local screening experiment, NOT a reproduction of x86_64 PGO instruction counts.
set -euo pipefail

ROOT="$HOME/projects/rust"
ORIG="$ROOT/rust-166095-original"
CAND="$ROOT/rust-166095-candidate-a"
BENCH="$ROOT/pr166095-bench-source"
OUT="$ROOT/pr166095-benchmark-$(date +%Y%m%d-%H%M%S)"
REV="e32072d6fba69046f740046dff555827d4d5cdb3"

test -d "$ORIG"
test -d "$CAND"
test -x "$ORIG/build/aarch64-apple-darwin/stage1/bin/rustc"
test -x "$CAND/build/aarch64-apple-darwin/stage1/bin/rustc"

ORIG_SHA="$(git -C "$ORIG" rev-parse HEAD)"
CAND_SHA="$(git -C "$CAND" rev-parse HEAD)"
if [[ "$ORIG_SHA" != "$CAND_SHA" ]]; then
  printf 'ERROR: Different base commits: %s vs %s\n' "$ORIG_SHA" "$CAND_SHA" >&2
  false
fi

# Inspect the actual source, not just the *unstaged* git diff.
# The old guard could reject an applied patch if it was staged or committed.
SOURCE_REL="compiler/rustc_next_trait_solver/src/canonical/mod.rs"
ORIG_SOURCE="$ORIG/$SOURCE_REL"
CAND_SOURCE="$CAND/$SOURCE_REL"
test -f "$ORIG_SOURCE"
test -f "$CAND_SOURCE"

if cmp -s "$ORIG_SOURCE" "$CAND_SOURCE"; then
  printf 'ERROR: Original and Candidate A sources are identical: %s\n' "$SOURCE_REL" >&2
  false
fi
if ! grep -Fq '#[inline(never)]' "$CAND_SOURCE" ||
   ! grep -Fq 'fn has_only_reflexive_outlives_components' "$CAND_SOURCE"; then
  printf 'ERROR: Candidate A noinline helper not present in the working source\n' >&2
  git -C "$CAND" status --short -- "$SOURCE_REL" >&2
  false
fi
if grep -Fq 'fn has_only_reflexive_outlives_components' "$ORIG_SOURCE"; then
  printf 'ERROR: Original already contains the experimental helper\n' >&2
  false
fi

git -C "$CAND" diff --check
printf 'PASS: Candidate A helper verified in source\n'
git -C "$CAND" status --short -- "$SOURCE_REL"

mkdir -p "$BENCH/src" "$OUT"
BASE_URL="https://raw.githubusercontent.com/rust-lang/rustc-perf/$REV/collector/compile-benchmarks/next-solver-stress/src"
for filename in \
  lib.rs \
  issue_158176_alias_cycles.rs \
  issue_158643_param_env.rs \
  issue_159933.rs \
  issue_254_c2e.rs \
  issue_267_opaque_blowup.rs
do
  if [[ ! -s "$BENCH/src/$filename" ]]; then
    printf 'Fetching %s\n' "$filename"
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 15 \
      "$BASE_URL/$filename" -o "$BENCH/src/$filename"
  fi
done

printf 'Git commit: %s\n' "$ORIG_SHA"
printf 'Benchmark revision: %s\n' "$REV"
printf 'Result directory: %s\n' "$OUT"
printf 'Original binary: %s\n' "$ORIG/build/aarch64-apple-darwin/stage1/bin/rustc"
printf 'Candidate binary: %s\n' "$CAND/build/aarch64-apple-darwin/stage1/bin/rustc"

python3 - "$BENCH/src/lib.rs" \
  "$ORIG/build/aarch64-apple-darwin/stage1/bin/rustc" \
  "$CAND/build/aarch64-apple-darwin/stage1/bin/rustc" \
  "$OUT" "$REV" "$ORIG_SHA" <<'PY'
import csv
import hashlib
import json
import os
import platform
import statistics
import subprocess
import sys
import time
from pathlib import Path

src, original, candidate, outdir, benchmark_rev, base_sha = sys.argv[1:]
src = Path(src).resolve()
outdir = Path(outdir).resolve()
reps = 24
warmups = 3

env = os.environ.copy()
for key in ("RUSTFLAGS", "RUSTC_WRAPPER", "CARGO_ENCODED_RUSTFLAGS"):
    env.pop(key, None)

compilers = {"Original": original, "CandidateA": candidate}
versions = {label: subprocess.check_output([path, "-vV"], text=True, env=env)
            for label, path in compilers.items()}
digest = hashlib.sha256()
for path in sorted(src.parent.glob("*.rs")):
    digest.update(path.name.encode())
    digest.update(path.read_bytes())

flags = [
    "--crate-name", "next_solver_stress",
    "--crate-type=lib",
    "--edition=2024",
    "-Znext-solver=globally",
    "-Zthreads=1",
    "-Ccodegen-units=1",
    "--emit=metadata",
]
rows = []
outputs = {}
def run(label, phase, iteration):
    destination = outdir / ("check-" + label + ".rmeta")
    cmd = [compilers[label], *flags, str(src), "-o", str(destination)]
    start = time.perf_counter_ns()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, env=env, check=False)
    duration_ms = (time.perf_counter_ns() - start) / 1e6
    if proc.returncode != 0:
        (outdir / ("failed-" + label + ".log")).write_text(proc.stderr)
        raise RuntimeError(f"{label} failed (exit={proc.returncode}):\n{proc.stderr[-4000:]}")
    if not destination.is_file():
        raise RuntimeError(f"{label} produced no metadata: {destination}")
    if phase == "sample":
        rows.append({"pair": iteration, "compiler": label, "ms": round(duration_ms, 4)})
    print(f"{phase:6s} {iteration:02d} {label:10s} {duration_ms:9.3f} ms",
          flush=True)

# AB / BA order balances drift due to thermal throttling and background work.
for iteration in range(1, warmups + 1):
    for label in (("Original", "CandidateA") if iteration % 2 else ("CandidateA", "Original")):
        run(label, "warmup", iteration)
for iteration in range(1, reps + 1):
    for label in (("Original", "CandidateA") if iteration % 2 else ("CandidateA", "Original")):
        run(label, "sample", iteration)

with (outdir / "samples.csv").open("w", newline="") as stream:
    writer = csv.DictWriter(stream, fieldnames=["pair", "compiler", "ms"])
    writer.writeheader()
    writer.writerows(rows)

values = {label: [row["ms"] for row in rows if row["compiler"] == label]
          for label in compilers}
med = {label: statistics.median(values[label]) for label in compilers}
delta = (med["CandidateA"] / med["Original"] - 1) * 100
summary = {
    "purpose": "macOS ARM64, non-PGO screening only",
    "base_git_commit": base_sha,
    "rustc_perf_revision": benchmark_rev,
    "benchmark_sha256": digest.hexdigest(),
    "system": platform.platform(),
    "compilers": versions,
    "flags": flags,
    "warmups_per_compiler": warmups,
    "samples_per_compiler": reps,
    "median_ms": med,
    "mean_ms": {label: statistics.mean(values[label]) for label in compilers},
    "min_ms": {label: min(values[label]) for label in compilers},
    "max_ms": {label: max(values[label]) for label in compilers},
    "candidate_vs_original_median_percent": delta,
}
(outdir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print("\n=== Paired timing summary ===")
print(f"Original median:   {med['Original']:.3f} ms")
print(f"Candidate A median: {med['CandidateA']:.3f} ms")
print(f"Candidate A delta:  {delta:+.3f}%")
print(f"Evidence: {outdir / 'summary.json'}")
print("Interpretation: local non-PGO screening; not proof of the x86_64 PGO result.")
PY
