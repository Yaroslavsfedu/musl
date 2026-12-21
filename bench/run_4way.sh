#!/usr/bin/env bash
# run_4way.sh - build musl in 4 isolated configurations, run the
# bench/bench_runner.c microbenchmarks against each static libc.a,
# merge the results into bench/results/bench_results.json and render
# plots + a Markdown summary via bench/plot_results.py.
#
# Configurations:
#   stock-Os    upstream base commit, musl default flags (-Os based)
#   stock-O3v3  upstream base commit, CFLAGS="-O3 -march=x86-64-v3"
#   fork-Os     current fork HEAD/worktree, musl default flags
#   fork-O3v3   current fork HEAD/worktree, CFLAGS="-O3 -march=x86-64-v3
#               -flto -ffat-lto-objects" (fully LTO-built library)
#
# The bench runner is compiled with -O2 for the Os configs and with
# "-O3 -march=x86-64-v3 -flto" for stock-O3v3.  fork-O3v3 additionally
# LTO-builds musl itself (-flto -ffat-lto-objects, possible since the
# __used__/__externally_visible__ annotations on the asm-referenced
# entry points _start_c/_dlstart_c/__dls2; the unpatched stock sources
# fail to link libc.so with -flto, hence stock-O3v3 stays non-LTO).
# Its runner is compiled with "-flto -fno-builtin": GCC's LTO plugin
# omits undefined references to built-in functions (printf, malloc,
# ...) from slim objects' IR symbol tables, so the linker would not
# extract the members defining them from an LTO-built archive;
# -fno-builtin on the runner translation unit only (the measured
# library entry points are called the same way) restores extraction.
# See bench/README.md.
#
# Environment overrides:
#   STOCK_REF            base commit for "stock" (default: the fork's
#                        recorded base, an ancestor of HEAD)
#   MUSL_UPSTREAM_URL    fallback clone URL if STOCK_REF is not present
#                        locally (default: https://git.musl-libc.org/musl.git)
#   BENCH_WORKDIR        scratch/build dir (default: bench/work)
#   BENCH_RESULTS_DIR    output dir (default: bench/results)
#   BENCH_OS_CFLAGS      CFLAGS for the Os musl builds (default: empty,
#                        i.e. musl's own defaults; this also keeps the
#                        fork-Os libc.a sha256 identical to a plain
#                        default build of HEAD)
#   BENCH_O3_CFLAGS      CFLAGS for the stock-O3v3 musl build
#                        (default: -O3 -march=x86-64-v3)
#   BENCH_FORK_O3_CFLAGS CFLAGS for the fork-O3v3 musl build
#                        (default: -O3 -march=x86-64-v3 -flto
#                         -ffat-lto-objects)
#   BENCH_OS_RUNNER_FLAGS / BENCH_O3_RUNNER_FLAGS /
#   BENCH_FORK_O3_RUNNER_FLAGS
#   PYTHON               python3 to use (default: python3)
#   JOBS                 parallel make jobs (default: nproc)
#   BENCH_SKIP_CPU_CHECK=1   skip the AVX2/FMA/BMI2 host check

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${BENCH_WORKDIR:-$ROOT/bench/work}"
RESULTS="${BENCH_RESULTS_DIR:-$ROOT/bench/results}"
STOCK_REF="${STOCK_REF:-77eea77896d23fe8fb8455c5057d349267974a4f}"
UPSTREAM_URL="${MUSL_UPSTREAM_URL:-https://git.musl-libc.org/musl.git}"
PYTHON="${PYTHON:-python3}"
JOBS="${JOBS:-$(nproc)}"

OS_CFLAGS="${BENCH_OS_CFLAGS:-}"
O3_CFLAGS="${BENCH_O3_CFLAGS:--O3 -march=x86-64-v3}"
OS_RUNNER_FLAGS="${BENCH_OS_RUNNER_FLAGS:--O2}"
O3_RUNNER_FLAGS="${BENCH_O3_RUNNER_FLAGS:--O3 -march=x86-64-v3 -flto}"
FORK_O3_CFLAGS="${BENCH_FORK_O3_CFLAGS:--O3 -march=x86-64-v3 -flto -ffat-lto-objects}"
FORK_O3_RUNNER_FLAGS="${BENCH_FORK_O3_RUNNER_FLAGS:--O3 -march=x86-64-v3 -flto -fno-builtin}"

log() { printf '\n=== %s ===\n' "$*"; }

check_cpu() {
	[ "${BENCH_SKIP_CPU_CHECK:-0}" = "1" ] && return 0
	local missing=""
	for f in avx2 fma bmi2; do
		grep -qw "$f" /proc/cpuinfo 2>/dev/null || missing="$missing $f"
	done
	if [ -n "$missing" ]; then
		echo "error: host CPU lacks x86-64-v3 features:$missing" >&2
		echo "O3v3 (-march=x86-64-v3) binaries would SIGILL here." >&2
		echo "Set BENCH_SKIP_CPU_CHECK=1 to run anyway." >&2
		exit 1
	fi
	echo "host CPU: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')"
}

resolve_stock_src() {
	local dest="$WORK/stock-src"
	rm -rf "$dest"
	mkdir -p "$dest"
	if git -C "$ROOT" cat-file -e "$STOCK_REF^{commit}" 2>/dev/null; then
		echo "stock: using local commit $STOCK_REF via git archive"
		git -C "$ROOT" archive "$STOCK_REF" | tar -x -C "$dest"
	else
		echo "stock: $STOCK_REF not present locally, cloning $UPSTREAM_URL"
		local clone="$WORK/upstream-clone"
		if [ ! -d "$clone/.git" ]; then
			git clone --quiet "$UPSTREAM_URL" "$clone"
		fi
		git -C "$clone" archive "$STOCK_REF" | tar -x -C "$dest"
	fi
}

# build_and_bench <label> <srcdir> <musl CFLAGS> <runner flags>
build_and_bench() {
	local label="$1" srcdir="$2" musl_cflags="$3" runner_flags="$4"
	local bdir="$WORK/$label/build"
	local prefix="$WORK/$label/prefix"
	local cdir="$WORK/$label"

	log "$label (musl CFLAGS='${musl_cflags:-<musl defaults>}', runner '${runner_flags}')"
	# Always build from a clean tree: make does not track CFLAGS
	# changes, and some object dependencies are incomplete (e.g.
	# Scrt1.o vs crt1.c), so incremental reuse across flag changes
	# or source edits could silently test stale objects.
	rm -rf "$bdir" "$prefix"
	mkdir -p "$bdir" "$cdir" "$prefix"

	# shellcheck disable=SC2086
	(cd "$bdir" \
		&& "$srcdir/configure" --prefix="$prefix" CFLAGS="$musl_cflags" \
			>configure.log 2>&1 \
		&& make -j"$JOBS" >build.log 2>&1 \
		&& make install >install.log 2>&1) \
		|| { echo "error: $label build failed, see $bdir/*.log" >&2; exit 1; }

	sha256sum "$bdir/lib/libc.a" "$bdir/lib/libc.so" | tee "$cdir/sha256.txt"

	# Compile the runner statically against THIS build's musl.
	# Prefer the installed musl-gcc wrapper; fall back to the specs
	# file with the host gcc.  Either way the runner links the tested
	# libc.a, never the host glibc (the runner also self-checks via
	# the musl-only __libc_version symbol at runtime).
	# shellcheck disable=SC2086
	if [ -x "$prefix/bin/musl-gcc" ]; then
		"$prefix/bin/musl-gcc" $runner_flags -static \
			-o "$cdir/bench_runner" "$ROOT/bench/bench_runner.c" -lm
	else
		gcc $runner_flags -specs "$prefix/lib/musl-gcc.specs" -static \
			-o "$cdir/bench_runner" "$ROOT/bench/bench_runner.c" -lm
	fi

	# Linkage proof: musl-only symbol present, binary is static.
	# NB: no grep -q here: with pipefail, grep exiting on the first
	# match SIGPIPEs nm/ldd and the pipeline spuriously "fails".
	nm "$cdir/bench_runner" | grep -w __libc_version >/dev/null \
		|| { echo "error: $label runner lacks musl __libc_version" >&2; exit 1; }
	if ldd "$cdir/bench_runner" 2>/dev/null | grep "=>" >/dev/null; then
		echo "error: $label runner is dynamically linked" >&2
		exit 1
	fi

	"$cdir/bench_runner" "$label" "$cdir/result.json"
	grep -q '"musl_selfcheck": "ok"' "$cdir/result.json" \
		|| { echo "error: $label runner musl self-check failed" >&2; exit 1; }
	echo "$label: done -> $cdir/result.json"
}

merge_results() {
	log "merging results"
	mkdir -p "$RESULTS"
	"$PYTHON" - "$RESULTS/bench_results.json" \
		"$WORK/stock-Os/result.json" \
		"$WORK/stock-O3v3/result.json" \
		"$WORK/fork-Os/result.json" \
		"$WORK/fork-O3v3/result.json" <<'PYEOF'
import json, sys
out_path, inputs = sys.argv[1], sys.argv[2:]
configs = []
for path in inputs:
    with open(path) as f:
        configs.append(json.load(f))
with open(out_path, "w") as f:
    json.dump({"configs": configs}, f, indent=2)
print(f"wrote {out_path} ({len(configs)} configs)")
PYEOF
}

main() {
	check_cpu
	mkdir -p "$WORK" "$RESULTS"

	resolve_stock_src
	local stock_src="$WORK/stock-src"

	build_and_bench "stock-Os"   "$stock_src" "$OS_CFLAGS"  "$OS_RUNNER_FLAGS"
	build_and_bench "stock-O3v3" "$stock_src" "$O3_CFLAGS"  "$O3_RUNNER_FLAGS"
	build_and_bench "fork-Os"    "$ROOT"      "$OS_CFLAGS"  "$OS_RUNNER_FLAGS"
	build_and_bench "fork-O3v3"  "$ROOT"      "$FORK_O3_CFLAGS"  "$FORK_O3_RUNNER_FLAGS"

	merge_results

	log "rendering plots and summary"
	"$PYTHON" "$ROOT/bench/plot_results.py" \
		"$RESULTS/bench_results.json" "$RESULTS"

	log "done"
	echo "results: $RESULTS/bench_results.json"
	echo "plots:   $RESULTS/memory_*.png $RESULTS/math.png"
	echo "summary: $RESULTS/summary.md"
}

main "$@"
