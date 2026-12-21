/*
 * bench_runner.c - microbenchmark runner for musl hot paths.
 *
 * This program is linked STATICALLY against the musl libc.a under test
 * (via the musl-gcc wrapper installed from that very build), never
 * against the host glibc.  A link-time self-check (__libc_version, a
 * symbol only musl provides), asm volatile barriers and runtime sink
 * accumulation keep the measurements honest and prevent the compiler
 * from optimising the measured calls away.
 *
 * Timing: serialized rdtscp (cpuid + rdtscp + lfence), one warmup
 * batch, 7 measured repetitions; reports min/median cycles per
 * operation and derived throughput (GB/s for memory, Mops/s for math).
 *
 * Usage: bench_runner <config-label> [output.json]
 * Output: machine-readable JSON on stdout or in the given file.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
#include <time.h>

/* Provided only by musl (src/internal/version.c).  Referencing it makes
 * a wrong-libc link fail at build time instead of silently measuring
 * the host glibc. */
extern const char __libc_version[];

static void die(const char *msg)
{
	fprintf(stderr, "bench_runner: FAIL: %s\n", msg);
	exit(2);
}

/* ------------------------------------------------------------------ */
/* Serialized rdtscp timestamp.                                        */
/* ------------------------------------------------------------------ */
static inline uint64_t bench_now(void)
{
	unsigned int lo, hi;
	__asm__ volatile(
		"cpuid\n\t"
		"rdtscp\n\t"
		"lfence"
		: "=a"(lo), "=d"(hi)
		: "a"(0)
		: "ecx", "ebx", "memory");
	return ((uint64_t)hi << 32) | (uint64_t)lo;
}

static double calibrate_tsc_hz(void)
{
	struct timespec a, b;
	uint64_t t0, t1;
	double elapsed = 0.0;

	clock_gettime(CLOCK_MONOTONIC, &a);
	t0 = bench_now();
	while (elapsed < 0.05) {
		clock_gettime(CLOCK_MONOTONIC, &b);
		elapsed = (double)(b.tv_sec - a.tv_sec)
			+ (double)(b.tv_nsec - a.tv_nsec) / 1e9;
	}
	t1 = bench_now();
	return (double)(t1 - t0) / elapsed;
}

/* ------------------------------------------------------------------ */
/* Helpers.                                                            */
/* ------------------------------------------------------------------ */
#define REPS 7

static int cmp_double(const void *pa, const void *pb)
{
	double a = *(const double *)pa, b = *(const double *)pb;
	return (a > b) - (a < b);
}

static double median_of(const double *v, int n)
{
	double tmp[REPS];
	memcpy(tmp, v, sizeof(double) * n);
	qsort(tmp, n, sizeof(double), cmp_double);
	return tmp[n / 2];
}

static double min_of(const double *v, int n)
{
	double m = v[0];
	for (int i = 1; i < n; i++)
		if (v[i] < m)
			m = v[i];
	return m;
}

static uint64_t lcg_state = 0x9E3779B97F4A7C15ull;
static uint32_t lcg_next(void)
{
	lcg_state = lcg_state * 6364136223846793005ull + 1442695040888963407ull;
	return (uint32_t)(lcg_state >> 32);
}

/* CPU model / feature detection from /proc/cpuinfo (best effort). */
static char cpu_model[128] = "unknown";
static int cpu_avx2, cpu_fma, cpu_bmi2;

static void detect_cpu(void)
{
	FILE *f = fopen("/proc/cpuinfo", "r");
	char line[1024];

	if (!f)
		return;
	while (fgets(line, sizeof(line), f)) {
		if (!strncmp(line, "model name", 10)) {
			const char *p = strchr(line, ':');
			if (p) {
				size_t len;
				p++;
				while (*p == ' ')
					p++;
				len = strcspn(p, "\n");
				if (len >= sizeof(cpu_model))
					len = sizeof(cpu_model) - 1;
				memcpy(cpu_model, p, len);
				cpu_model[len] = '\0';
			}
		} else if (!strncmp(line, "flags", 5)) {
			cpu_avx2 = strstr(line, " avx2") != NULL;
			cpu_fma = strstr(line, " fma") != NULL;
			cpu_bmi2 = strstr(line, " bmi2") != NULL;
			break;
		}
	}
	fclose(f);
}

static void json_escape(FILE *out, const char *s)
{
	for (; *s; s++) {
		if (*s == '"' || *s == '\\')
			fprintf(out, "\\%c", *s);
		else if ((unsigned char)*s < 0x20)
			fprintf(out, "\\u%04x", *s);
		else
			fputc(*s, out);
	}
}

/* ------------------------------------------------------------------ */
/* Buffers and naive references: correctness checks must not rely on   */
/* the functions under test.                                           */
/* ------------------------------------------------------------------ */
#define BUF_SIZE ((size_t)2 * 1024 * 1024 + 8192)
#define ALIGN_PAD 64

static unsigned char *src_buf, *dst_buf, *scratch;

static void ref_copy(void *d, const void *s, size_t n)
{
	unsigned char *dd = d;
	const unsigned char *ss = s;
	for (size_t i = 0; i < n; i++)
		dd[i] = ss[i];
}

static int ref_cmp(const void *a, const void *b, size_t n)
{
	const unsigned char *pa = a, *pb = b;
	for (size_t i = 0; i < n; i++)
		if (pa[i] != pb[i])
			return (int)pa[i] - (int)pb[i];
	return 0;
}

static void check_canary(const unsigned char *base, size_t off, size_t n)
{
	for (size_t i = n; i < n + 16; i++)
		if (base[off + i] != 0xAA)
			die("canary overwritten past destination end");
}

static void correctness_checks(void)
{
	static const size_t sizes[] = {
		0, 1, 2, 3, 7, 8, 15, 16, 17, 31, 32, 63, 64, 65,
		127, 128, 255, 256, 257, 1024, 4097
	};
	static const size_t offs[] = { 0, 1, 3, 7 };

	for (size_t i = 0; i < BUF_SIZE; i++)
		src_buf[i] = (unsigned char)(i * 131u + 7u);

	for (unsigned si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
		size_t n = sizes[si];
		for (unsigned oi = 0; oi < sizeof(offs) / sizeof(offs[0]); oi++) {
			size_t doff = offs[oi], soff = offs[(oi + 1) % 4];
			unsigned char *d = dst_buf + doff;
			const unsigned char *s = src_buf + soff;

			memset(dst_buf, 0xAA, BUF_SIZE);
			if (memcpy(d, s, n) != d || ref_cmp(d, s, n) != 0)
				die("memcpy mismatch");
			check_canary(dst_buf, doff, n);

			memset(dst_buf, 0xAA, BUF_SIZE);
			if (memset(d, 0x5A, n) != d)
				die("memset return value");
			for (size_t i = 0; i < n; i++)
				if (d[i] != 0x5A)
					die("memset mismatch");
			check_canary(dst_buf, doff, n);

			memset(dst_buf, 0xAA, BUF_SIZE);
			ref_copy(scratch, s, n);
			if (memmove(d, s, n) != d || ref_cmp(d, scratch, n) != 0)
				die("memmove mismatch");
			check_canary(dst_buf, doff, n);

			if (memcmp(s, s, n) != 0)
				die("memcmp equal buffers nonzero");
			if (n > 0) {
				/* Difference in the last byte; for n > 1 also a
				 * difference only in the first byte.  (For n == 1
				 * both are the same byte.) */
				ref_copy(scratch, s, n);
				scratch[n - 1] ^= 0xFF;
				if (memcmp(s, scratch, n) == 0)
					die("memcmp missed last-byte difference");
				if (n > 1) {
					scratch[0] ^= 0xFF;
					scratch[n - 1] ^= 0xFF;
					if (memcmp(s, scratch, n) == 0)
						die("memcmp missed first-byte difference");
					scratch[0] ^= 0xFF;
				} else {
					scratch[0] ^= 0xFF;
				}
				if (memcmp(s, scratch, n) != 0)
					die("memcmp false positive");
			}
		}
	}

	/* Overlapping memmove in both directions, vs snapshot reference. */
	{
		static const size_t n = 1024;

		memcpy(scratch, src_buf, n + 64);
		memmove(src_buf + 3, src_buf, n);
		for (size_t i = 0; i < n; i++)
			if (src_buf[3 + i] != scratch[i])
				die("memmove overlap forward");

		memcpy(scratch, src_buf, n + 64);
		memmove(src_buf, src_buf + 3, n);
		for (size_t i = 0; i < n; i++)
			if (src_buf[i] != scratch[3 + i])
				die("memmove overlap backward");
	}

	/* Math sanity: exact special values + one known constant. */
	if (expf(0.0f) != 1.0f || logf(1.0f) != 0.0f || sqrtf(4.0f) != 2.0f
	    || sinf(0.0f) != 0.0f || cosf(0.0f) != 1.0f
	    || tanhf(0.0f) != 0.0f)
		die("math special values");
	if (fabsf(expf(1.0f) - 2.7182818f) > 1e-6f)
		die("expf(1) inaccurate");
}

/* ------------------------------------------------------------------ */
/* Memory benchmarks: one explicit timed loop per function so the hot  */
/* loop contains no dispatch switch.  Results feed a sink that is      */
/* printed and passed through an asm volatile barrier, which prevents  */
/* dead-code elimination of the measured calls.                        */
/* ------------------------------------------------------------------ */
struct bench_out {
	double cyc_min;
	double cyc_med;
};

static void bench_memcpy(const unsigned char *s, unsigned char *d,
			 size_t n, int iters, uint64_t *sink,
			 struct bench_out *res)
{
	double per_op[REPS];
	for (int r = 0; r < REPS; r++) {
		uint64_t t0 = bench_now();
		for (int i = 0; i < iters; i++)
			memcpy(d, s, n);
		uint64_t t1 = bench_now();
		*sink += d[n - 1];
		per_op[r] = (double)(t1 - t0) / (double)iters;
	}
	__asm__ volatile("" : "+r"(*sink) : : "memory");
	res->cyc_min = min_of(per_op, REPS);
	res->cyc_med = median_of(per_op, REPS);
}

static void bench_memset(unsigned char *d, size_t n, int iters,
			 uint64_t *sink, struct bench_out *res)
{
	double per_op[REPS];
	for (int r = 0; r < REPS; r++) {
		uint64_t t0 = bench_now();
		for (int i = 0; i < iters; i++)
			memset(d, 0x5A, n);
		uint64_t t1 = bench_now();
		*sink += d[n - 1];
		per_op[r] = (double)(t1 - t0) / (double)iters;
	}
	__asm__ volatile("" : "+r"(*sink) : : "memory");
	res->cyc_min = min_of(per_op, REPS);
	res->cyc_med = median_of(per_op, REPS);
}

static void bench_memmove(const unsigned char *s, unsigned char *d,
			  size_t n, int iters, uint64_t *sink,
			  struct bench_out *res)
{
	double per_op[REPS];
	for (int r = 0; r < REPS; r++) {
		uint64_t t0 = bench_now();
		for (int i = 0; i < iters; i++)
			memmove(d, s, n);
		uint64_t t1 = bench_now();
		*sink += d[n - 1];
		per_op[r] = (double)(t1 - t0) / (double)iters;
	}
	__asm__ volatile("" : "+r"(*sink) : : "memory");
	res->cyc_min = min_of(per_op, REPS);
	res->cyc_med = median_of(per_op, REPS);
}

static void bench_memcmp(const unsigned char *a, const unsigned char *b,
			 size_t n, int iters, uint64_t *sink,
			 struct bench_out *res)
{
	double per_op[REPS];
	/* memcmp is a pure builtin: called directly in a loop over
	 * unmodified buffers, the compiler hoists it out as
	 * loop-invariant and the measurement degenerates to the
	 * empty-loop cost.  Calling through a volatile function pointer
	 * makes the target opaque (no builtin folding, no LICM) at the
	 * cost of one reload + indirect call per iteration. */
	typedef int (*memcmp_fn)(const void *, const void *, size_t);
	memcmp_fn volatile fn = (memcmp_fn)memcmp;

	for (int r = 0; r < REPS; r++) {
		uint64_t t0 = bench_now();
		for (int i = 0; i < iters; i++)
			*sink += (uint64_t)(uint32_t)fn(a, b, n);
		uint64_t t1 = bench_now();
		per_op[r] = (double)(t1 - t0) / (double)iters;
	}
	__asm__ volatile("" : "+r"(*sink) : : "memory");
	res->cyc_min = min_of(per_op, REPS);
	res->cyc_med = median_of(per_op, REPS);
}

static void run_memory_benchmarks(FILE *out, double tsc_hz, int *first)
{
	static const struct {
		size_t n;
		int iters;
	} cases[] = {
		{16, 2000000}, {64, 1000000}, {256, 400000}, {1024, 100000},
		{4096, 20000}, {65536, 2000}, {1048576, 200},
	};
	static const char *const fnames[] = {
		"memcpy", "memset", "memmove", "memcmp"
	};

	/* memcmp needs equal buffers: dst mirrors the src pattern. */
	for (size_t i = 0; i < BUF_SIZE; i++)
		dst_buf[i] = src_buf[i];

	for (unsigned fi = 0; fi < 4; fi++) {
		for (unsigned ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ci++) {
			size_t n = cases[ci].n;
			int iters = cases[ci].iters;
			for (int unaligned = 0; unaligned <= 1; unaligned++) {
				const unsigned char *s = src_buf + (unaligned ? 3 : 0);
				unsigned char *d = dst_buf + (unaligned ? 3 : 0);
				uint64_t sink = 0;
				struct bench_out res;

				/* Warmup batch (untimed): cache/TLB heating. */
				switch (fi) {
				case 0: memcpy(d, s, n); break;
				case 1: memset(d, 0x5A, n); break;
				case 2: memmove(d, s, n); break;
				default: sink += (uint64_t)(uint32_t)memcmp(s, d, n); break;
				}

				switch (fi) {
				case 0: bench_memcpy(s, d, n, iters, &sink, &res); break;
				case 1: bench_memset(d, n, iters, &sink, &res); break;
				case 2: bench_memmove(s, d, n, iters, &sink, &res); break;
				default: bench_memcmp(s, d, n, iters, &sink, &res); break;
				}

				fprintf(out, "%s\n    {\"category\": \"memory\", "
					"\"func\": \"%s\", \"size\": %zu, "
					"\"align\": \"%s\", "
					"\"cycles_op_min\": %.3f, "
					"\"cycles_op_median\": %.3f, "
					"\"gbps\": %.3f, \"iters\": %d, "
					"\"sink\": %llu}",
					*first ? "" : ",", fnames[fi], n,
					unaligned ? "unaligned+3" : "aligned",
					res.cyc_min, res.cyc_med,
					(double)n * tsc_hz / res.cyc_med / 1e9,
					iters, (unsigned long long)sink);
				*first = 0;
			}
		}
	}
}

/* ------------------------------------------------------------------ */
/* String benchmarks (strlen/strcmp over NUL-terminated buffers).     */
/* ------------------------------------------------------------------ */

static void bench_strlen(const unsigned char *s, int iters,
			 uint64_t *sink, struct bench_out *res)
{
	double per_op[REPS];
	/* Pure builtin like memcmp: indirect through a volatile
	 * function pointer so the compiler cannot hoist the call
	 * out of the loop (see bench_memcmp). */
	typedef size_t (*strlen_fn)(const char *);
	strlen_fn volatile fn = (strlen_fn)strlen;

	for (int r = 0; r < REPS; r++) {
		uint64_t t0 = bench_now();
		for (int i = 0; i < iters; i++)
			*sink += (uint64_t)fn((const char *)s);
		uint64_t t1 = bench_now();
		per_op[r] = (double)(t1 - t0) / (double)iters;
	}
	__asm__ volatile("" : "+r"(*sink) : : "memory");
	res->cyc_min = min_of(per_op, REPS);
	res->cyc_med = median_of(per_op, REPS);
}

static void bench_strcmp(const unsigned char *a, const unsigned char *b,
			 int iters, uint64_t *sink, struct bench_out *res)
{
	double per_op[REPS];
	typedef int (*strcmp_fn)(const char *, const char *);
	strcmp_fn volatile fn = (strcmp_fn)strcmp;

	for (int r = 0; r < REPS; r++) {
		uint64_t t0 = bench_now();
		for (int i = 0; i < iters; i++)
			*sink += (uint64_t)(uint32_t)fn((const char *)a,
							(const char *)b);
		uint64_t t1 = bench_now();
		per_op[r] = (double)(t1 - t0) / (double)iters;
	}
	__asm__ volatile("" : "+r"(*sink) : : "memory");
	res->cyc_min = min_of(per_op, REPS);
	res->cyc_med = median_of(per_op, REPS);
}

static void run_string_benchmarks(FILE *out, double tsc_hz, int *first)
{
	static const struct {
		size_t n;
		int iters;
	} cases[] = {
		{16, 2000000}, {64, 1000000}, {256, 400000}, {4096, 20000},
	};
	static const char *const fnames[] = { "strlen", "strcmp" };

	for (unsigned ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ci++) {
		size_t n = cases[ci].n;
		int iters = cases[ci].iters;
		for (int unaligned = 0; unaligned <= 1; unaligned++) {
			unsigned char *s = src_buf + (unaligned ? 3 : 0);
			unsigned char *d = dst_buf + (unaligned ? 3 : 0);
			struct bench_out res;

			/* string of length n: nonzero fill (1..251) +
			 * terminator; dst mirrors src so strcmp
			 * compares equal strings over the full length */
			for (size_t i = 0; i < n; i++)
				s[i] = (unsigned char)((i * 131u + 7u) % 251u + 1u);
			s[n] = 0;
			memcpy(d, s, n + 1);

			/* honesty check: a wrong length/sign here
			 * would silently corrupt the GB/s figures */
			if (strlen((const char *)s) != n)
				die("bench strlen self-check");
			if (strcmp((const char *)s, (const char *)d) != 0)
				die("bench strcmp self-check");

			/* warmup (untimed): cache heating */
			(void)strlen((const char *)s);
			(void)strcmp((const char *)s, (const char *)d);

			for (unsigned fi = 0; fi < 2; fi++) {
				uint64_t sink = 0;
				if (fi == 0)
					bench_strlen(s, iters, &sink, &res);
				else
					bench_strcmp(s, d, iters, &sink, &res);

				fprintf(out, "%s\n    {\"category\": \"string\", "
					"\"func\": \"%s\", \"size\": %zu, "
					"\"align\": \"%s\", "
					"\"cycles_op_min\": %.3f, "
					"\"cycles_op_median\": %.3f, "
					"\"gbps\": %.3f, \"iters\": %d, "
					"\"sink\": %llu}",
					*first ? "" : ",", fnames[fi], n,
					unaligned ? "unaligned+3" : "aligned",
					res.cyc_min, res.cyc_med,
					(double)n * tsc_hz / res.cyc_med / 1e9,
					iters, (unsigned long long)sink);
				*first = 0;
			}
		}
	}
}

/* ------------------------------------------------------------------ */
/* Math benchmarks.                                                    */
/* ------------------------------------------------------------------ */
#define MATH_N 65536
#define MATH_INNER_REPS 16

static float *math_in;

#define DEFINE_MATH_BENCH(FNAME, EXPR)                                   \
static double bench_##FNAME(const float *in, size_t n, int inner)        \
{                                                                        \
	double acc = 0.0;                                                  \
	for (int r = 0; r < inner; r++)                                    \
		for (size_t i = 0; i < n; i++)                             \
			acc += (double)(EXPR);                           \
	__asm__ volatile("" : "+x"(acc) : : "memory");                   \
	return acc;                                                        \
}

DEFINE_MATH_BENCH(expf_, expf(in[i]))
DEFINE_MATH_BENCH(tanhf_, tanhf(in[i]))
DEFINE_MATH_BENCH(logf_, logf(in[i]))
DEFINE_MATH_BENCH(sqrtf_, sqrtf(in[i]))
DEFINE_MATH_BENCH(sinf_, sinf(in[i]))
DEFINE_MATH_BENCH(cosf_, cosf(in[i]))

typedef double (*math_fn)(const float *, size_t, int);

static double bench_math(math_fn fn, const float *in, size_t n,
			 double *cyc_min_out, double *sink_total)
{
	double per_op[REPS];
	(void)fn(in, n, 1); /* warmup */
	for (int r = 0; r < REPS; r++) {
		uint64_t t0 = bench_now();
		double acc = fn(in, n, MATH_INNER_REPS);
		uint64_t t1 = bench_now();
		*sink_total += acc;
		per_op[r] = (double)(t1 - t0)
			/ ((double)n * (double)MATH_INNER_REPS);
	}
	__asm__ volatile("" : : : "memory");
	*cyc_min_out = min_of(per_op, REPS);
	return median_of(per_op, REPS);
}

static void run_math_benchmarks(FILE *out, double tsc_hz, int *first)
{
	struct {
		const char *name;
		math_fn fn;
		int positive_only;
	} funcs[] = {
		{ "expf", bench_expf_, 0 },
		{ "tanhf", bench_tanhf_, 0 },
		{ "logf", bench_logf_, 1 },
		{ "sqrtf", bench_sqrtf_, 1 },
		{ "sinf", bench_sinf_, 0 },
		{ "cosf", bench_cosf_, 0 },
	};
	double sink_total = 0.0;

	for (unsigned fi = 0; fi < sizeof(funcs) / sizeof(funcs[0]); fi++) {
		/* Deterministic inputs in the requested ranges:
		 * [-10, 10] generally, (0, 100] for logf/sqrtf. */
		for (size_t i = 0; i < MATH_N; i++) {
			double u = (double)lcg_next() / 4294967296.0;
			if (funcs[fi].positive_only)
				math_in[i] = (float)(0.001 + u * 99.999);
			else
				math_in[i] = (float)(u * 20.0 - 10.0);
		}
		double cyc_min = 0.0;
		double cyc_med = bench_math(funcs[fi].fn, math_in, MATH_N,
					    &cyc_min, &sink_total);
		fprintf(out, "%s\n    {\"category\": \"math\", \"func\": \"%s\", "
			"\"n\": %d, \"cycles_op_min\": %.3f, "
			"\"cycles_op_median\": %.3f, \"mops\": %.3f, "
			"\"sink\": %.6f}",
			*first ? "" : ",", funcs[fi].name, MATH_N,
			cyc_min, cyc_med, tsc_hz / cyc_med / 1e6,
			sink_total);
		*first = 0;
	}
	__asm__ volatile("" : : : "memory");
	fprintf(stderr, "math sink (dead-code guard): %.6f\n", sink_total);
}

int main(int argc, char **argv)
{
	const char *label = argc > 1 ? argv[1] : "unknown";
	FILE *out = stdout;
	double tsc_hz;
	int first = 1;

	/* Link-time musl self-check: __libc_version exists only in musl.
	 * With glibc this program does not even link. */
	if (!__libc_version[0] || __libc_version[0] < '0' || __libc_version[0] > '9')
		die("__libc_version missing or implausible: not musl?");

	if (argc > 2) {
		out = fopen(argv[2], "w");
		if (!out)
			die("cannot open output file");
	}

	src_buf = aligned_alloc(ALIGN_PAD, BUF_SIZE);
	dst_buf = aligned_alloc(ALIGN_PAD, BUF_SIZE);
	scratch = aligned_alloc(ALIGN_PAD, BUF_SIZE);
	math_in = aligned_alloc(ALIGN_PAD, MATH_N * sizeof(float));
	if (!src_buf || !dst_buf || !scratch || !math_in)
		die("aligned_alloc failed");

	detect_cpu();
	correctness_checks();

	tsc_hz = calibrate_tsc_hz();
	if (tsc_hz < 1e8)
		die("implausible TSC frequency calibration");

	fprintf(out, "{\n  \"config\": \"");
	json_escape(out, label);
	fprintf(out, "\",\n  \"libc_version\": \"");
	json_escape(out, __libc_version);
	fprintf(out, "\",\n  \"musl_selfcheck\": \"ok\",\n");
	fprintf(out, "  \"tsc_hz\": %.0f,\n", tsc_hz);
	fprintf(out, "  \"cpu\": {\"model\": \"");
	json_escape(out, cpu_model);
	fprintf(out, "\", \"avx2\": %s, \"fma\": %s, \"bmi2\": %s},\n",
		cpu_avx2 ? "true" : "false", cpu_fma ? "true" : "false",
		cpu_bmi2 ? "true" : "false");
	fprintf(out, "  \"results\": [");

	run_memory_benchmarks(out, tsc_hz, &first);
	run_string_benchmarks(out, tsc_hz, &first);
	run_math_benchmarks(out, tsc_hz, &first);

	fprintf(out, "\n  ]\n}\n");
	if (out != stdout)
		fclose(out);
	return 0;
}
