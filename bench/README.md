# bench/ — 4-way musl microbenchmarks

Isolated from the library build: nothing under `bench/` is compiled by
the top-level `Makefile`, and `make` / `make install` of musl are
unaffected. Adding this directory does not change `libc.a`/`libc.so`
(fork-Os still hashes to the plain default-build sha256).

## Pipeline

```sh
bench/run_4way.sh            # builds 4 configs, runs benchmarks, renders plots
python3 bench/plot_results.py bench/results/bench_results.json bench/results
```

`run_4way.sh` builds, in isolated directories under `bench/work/`:

| config     | source                            | musl CFLAGS                | runner flags                    |
|------------|-----------------------------------|----------------------------|---------------------------------|
| stock-Os   | base commit (`STOCK_REF`)         | musl defaults (-Os based)  | `-O2`                           |
| stock-O3v3 | base commit (`STOCK_REF`)         | `-O3 -march=x86-64-v3`     | `-O3 -march=x86-64-v3 -flto`    |
| fork-Os    | current fork worktree             | musl defaults (-Os based)  | `-O2`                           |
| fork-O3v3  | current fork worktree             | `-O3 -march=x86-64-v3`     | `-O3 -march=x86-64-v3 -flto`    |

The stock source is extracted with `git archive $STOCK_REF`; if that
commit is not present locally (e.g. shallow clone), it is cloned from
`MUSL_UPSTREAM_URL` (default `https://git.musl-libc.org/musl.git`).
CI uses `fetch-depth: 0`, so the fork's base commit is available.

Outputs (`bench/results/`, git-ignored, uploaded as CI artifacts):
`bench_results.json`, `memory_memcpy.png`, `memory_memset.png`,
`memory_memmove.png`, `memory_memcmp.png`, `math.png`, `summary.md`
(the summary is also printed to stdout by `plot_results.py`).

## Runner (`bench_runner.c`)

* Linked **statically against the tested build's `libc.a`** through
  that build's installed `musl-gcc` wrapper (fallback: host gcc with
  the installed `musl-gcc.specs`). The host glibc is never involved;
  the runner additionally self-checks the musl-only `__libc_version`
  symbol at link time (referencing it) and at run time (JSON field
  `musl_selfcheck`), and `run_4way.sh` verifies with `nm`/`ldd` that
  the binary is static and musl-linked.
* Timing: serialized `rdtscp` (`cpuid; rdtscp; lfence`), TSC frequency
  calibrated against `CLOCK_MONOTONIC`, one warmup batch, 7 reps,
  min/median cycles/op; GB/s (memory) and Mops/s (math) derived from
  the calibrated TSC rate.
* Dead-code protection: results are accumulated into a sink that is
  passed through `asm volatile` barriers and printed; math inputs are
  generated at runtime (deterministic LCG), never compile-time
  constants.
* Correctness first: naive-reference checks for
  `memcpy`/`memset`/`memmove` (incl. overlap)/`memcmp` over odd sizes
  and offsets with canaries, plus math special-value sanity, run
  before any timing; a failure exits non-zero.
* Memory: `memcpy`, `memset`, `memmove`, `memcmp` at
  16 B, 64 B, 256 B, 1 KiB, 4 KiB, 64 KiB, 1 MiB; aligned and
  unaligned (+3) — buffers are reused across iterations, so small
  sizes measure cache-resident throughput (identical method for all
  configs, which is what an A/B comparison needs).
* Math: `expf`, `tanhf`, `logf`, `sqrtf`, `sinf`, `cosf` over
  65536 floats (deterministic range [-10, 10], resp. (0, 100] for
  `logf`/`sqrtf`).

## Why `-flto` is on the runner, not on musl

musl cannot be built with `-flto` as-is (verified with GCC 12):
a plain `-flto` library build fails to link `libc.so`
(`undefined reference to _dlstart_c` from ldso asm), and
`-ffat-lto-objects` objects fail the static runner link
(`undefined reference to _start_c` from crt asm) — LTO renames the
C symbols that musl's asm entry points reference. Fixing that means
changing the library, which is out of scope for the bench. So the
O3v3 configs build musl with `-O3 -march=x86-64-v3` and apply
`-flto` to the runner link, where it is harmless (single TU).

## Environment variables

See the header of `run_4way.sh` (`STOCK_REF`, `MUSL_UPSTREAM_URL`,
`BENCH_WORKDIR`, `BENCH_RESULTS_DIR`, `BENCH_*_CFLAGS`,
`BENCH_*_RUNNER_FLAGS`, `PYTHON`, `JOBS`, `BENCH_SKIP_CPU_CHECK`).

## Stress test (`stress_string.c`)

`bench/stress_string.c` is a standalone correctness stress test for
`memcpy`/`memmove`/`memset`/`memcmp` (not part of the timing
pipeline):

```sh
<prefix>/bin/musl-gcc -O2 -static -o stress_string bench/stress_string.c
./stress_string
```

It exhaustively covers sizes 0..4096 with all src/dst offset pairs
0..63, memmove overlap deltas -128..+128 at every size, large
overlapping copies (incl. the >1 MiB backward path), memset fill
bytes {0x00, 0x80, 0xff, 0x5a} with canaries and int truncation,
memcmp single-byte differences at every position (exact unsigned
result, incl. 0x00-vs-0xff and 0x7f-vs-0x80 sign pairs), and buffers
flush against `PROT_NONE` guard pages on both sides for all four
functions. It prints a PASS line with the total test count and
exits non-zero on the first failure.

## Exhaustive math verification (`stress_math.c`)

`bench/stress_math.c` verifies `expf`, `tanhf`, `logf`, `sinf`,
`cosf` and `sincosf` (both outputs) over **all 2^32 float bit
patterns** (attestation tool, not a CI test — a full run with
the six functions takes ~25 minutes):

```sh
<prefix>/bin/musl-gcc -O2 -static -pthread -o stress_math bench/stress_math.c
./stress_math
```

For every finite pattern it compares the result against a
high-precision reference and measures the error as
`|result - exact| / ulp_float(exact)` (spacing of floats around
the correctly rounded value, `2^-149` in the subnormal range):
double-precision `exp`/`tanh` for `expf`/`tanhf`, long-double
`logl` for `logf`, and for `sinf`/`cosf`/`sincosf` an exact
argument reduction modulo pi/2 (512-bit fixed-point `2/pi`
times the float significand gives the quadrant and remainder
to ~100 bits for every finite input, including |x| up to
3.4e38 where long double reduction is meaningless) followed
by a double-double Taylor evaluation. It also checks the
IEEE-754 specials: quiet NaN propagation, `expf(+Inf)=+Inf`,
`expf(-Inf)=+0`, `tanhf(+-Inf)=+-1`, `expf(+-0)=1`,
`tanhf(-0)=-0` sign preservation, `logf(+Inf)=+Inf`,
`logf(+-0)=-Inf`, `logf(x<0)=NaN`, `sinf(+-0)=+-0`,
`cosf(+-0)=1` and NaN results for `sinf`/`cosf`/`sincosf`
of +-Inf. The range
is split across threads (`STRESS_MATH_THREADS` overrides the
count). Exit status is non-zero if any pattern reaches
`>= 1.0` ULP error or a special case is mishandled; the
measured maxima for the AVX2/FMA implementations are
~0.50004 ULP (expf), ~0.50008 ULP (tanhf), ~0.50006 ULP
(logf) and ~0.5022 ULP (sinf, cosf, both sincosf outputs).

## CI

`.github/workflows/benchmark.yml` runs on push/PR (ubuntu-latest,
CPU AVX2/FMA/BMI2 check, `gcc` + `python3-matplotlib`), executes
`bench/run_4way.sh`, publishes `summary.md` to `$GITHUB_STEP_SUMMARY`
and uploads `bench/results/` as an artifact.
