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
| fork-O3v3  | current fork worktree             | `-O3 -march=x86-64-v3 -flto -ffat-lto-objects` | `-O3 -march=x86-64-v3 -flto -fno-builtin` |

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

## Building musl itself with `-flto`

musl builds with a global `-flto` requires the asm-referenced
C entry points to be marked
`__attribute__((__used__, __externally_visible__))` (they remain
`hidden`, so `nm -D` on `libc.so` is unchanged): without it, GCC's
LTO whole-program analysis cannot see the references from the
top-level asm stubs in `arch/x86_64/crt_arch.h` and privatizes
(eliminates/renames) the definitions, giving `undefined
reference to _dlstart_c` (ldso), `_start_c` (crt) and `__dls2` at
link time. The annotated symbols are `_start_c` (`crt/crt1.c`,
also `crt/Scrt1.c` via inclusion), `_dlstart_c` (`ldso/dlstart.c`,
also used as `_start_c` in `crt/rcrt1.c`) and `__dls2`
(`ldso/dynlink.c`, `crt/rcrt1.c`). Other asm-to-C references
(`__cancel`, `__dlsym`, `__sigsetjmp_tail`, the `__math_*`
helpers) cross translation-unit boundaries and survive LTO
without annotations, as verified by link tests.

The fork-O3v3 config therefore LTO-builds the library
(`-flto -ffat-lto-objects`, so `libc.a` works with both plain and
LTO final links, and `libc.so` links with pure `-flto` too).
stock-O3v3 deliberately stays non-LTO: the unpatched base sources
cannot be LTO-built at all (that is precisely the bug fixed by
the annotations), so no like-for-like LTO stock baseline exists;
the fork-O3v3 deltas thus include the effect of LTO on the C
parts on top of the asm implementations, which dominate.

One GCC limitation remains for *application* objects linked with
`-flto` against an LTO-built archive: the LTO plugin omits
undefined references to built-in functions (`printf`, `malloc`,
`free`, `puts`, ...) from slim objects' IR symbol tables, so the
linker does not extract the archive members defining them
(`undefined reference to printf` etc. from the program's
`.text.startup`). Compiling the application with `-fno-builtin`
(or linking `--whole-archive`) avoids it; the bench runner uses
`-fno-builtin` in fork-O3v3 for this reason (runner only — the
measured library entry points are called identically). With
`-ffat-lto-objects` the archive also links plainly without
`-flto`, which is how the Os configurations consume it
conceptually (they use their own non-LTO builds).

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
functions. For the `str*` functions it additionally covers all
lengths 0..4096 x offsets 0..63, `strnlen`/`strncmp` limit
accounting (n = 0, below/at/above the string, SIZE_MAX), `strchr`
absent/present/`'\0'`/truncating probes, `strcmp`/`strncmp`
mismatches at every position with exact unsigned-char differences
and sign-boundary pairs, and strings flush against the guard pages
with the terminator as the last mapped byte — for
`strcmp`/`strncmp` all length pairs to 130, i.e. every
offset-residue combination, so neither side may read into the next
page before a difference, terminator, or the `n` limit is reached.
It prints a PASS line with the total test count and exits non-zero
on the first failure.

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
