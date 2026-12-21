/*
 * stress_math.c - exhaustive ULP verifier for expf/tanhf.
 *
 * Iterates over ALL 2^32 float bit patterns, computes the
 * functions under test and compares them against the double
 * precision reference exp((double)x) / tanh((double)x) from
 * libm.  For finite results the error is measured in float
 * ULPs as |(double)result - exact| / ulp_float(exact), where
 * ulp_float is the spacing of floats around the correctly
 * rounded value (2^-149 in the subnormal range).  The test
 * passes iff the maximum error over all patterns is < 1.0 ULP
 * for both functions, and the IEEE-754 special cases hold:
 * quiet NaN propagation for expf/tanhf, expf(+Inf)=+Inf,
 * expf(-Inf)=+0, tanhf(+-Inf)=+-1, expf(+-0)=1, and
 * tanhf(-0)=-0 with the sign preserved.
 *
 * Link against the musl build under test, e.g.:
 *   <prefix>/bin/musl-gcc -O2 -static -pthread \
 *       -o stress_math bench/stress_math.c
 * (plain host gcc also works, e.g. to test standalone asm
 * objects with renamed symbols via -DSTRESS_MATH_RENAME plus
 * the renamed .o files, -lm -pthread).
 *
 * The pattern range is split across threads (one per online
 * CPU, override with STRESS_MATH_THREADS).  A full run takes
 * a few minutes; it is an attestation tool, not a CI test.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
#include <pthread.h>
#include <unistd.h>

#ifdef STRESS_MATH_RENAME
/* Standalone-asm mode: test tm_expf/tm_tanhf instead of the
 * libm expf/tanhf.  Done after the headers because glibc's
 * mathcalls.h builds the expf/tanhf declarations from macros
 * that a command-line -Dexpf would corrupt. */
float tm_expf(float);
float tm_tanhf(float);
#define expf tm_expf
#define tanhf tm_tanhf
#endif

static float bf(uint32_t u)
{
	float f;
	memcpy(&f, &u, 4);
	return f;
}

static uint32_t fb(float f)
{
	uint32_t u;
	memcpy(&u, &f, 4);
	return u;
}

/* Spacing of floats around the (finite) float f, as a double. */
static double ulp_of(float f)
{
	uint32_t b = fb(f);
	int e = (int)((b >> 23) & 0xff);
	int ue = (e == 0) ? -149 : e - 127 - 23;
	uint64_t bits = (uint64_t)(ue + 1023) << 52;
	double d;
	memcpy(&d, &bits, 8);
	return d;
}

struct result {
	uint64_t lo, hi;		/* pattern range [lo, hi) */
	double max_e, max_t;		/* max ULP error */
	uint64_t argmax_e, argmax_t;	/* pattern achieving it */
	uint64_t bad;			/* failures (>= 1 ULP or special) */
	uint64_t misround_e, misround_t;/* != correctly rounded float */
	int printed;
};

static void note_bad(struct result *r, uint64_t pat, const char *what)
{
	r->bad++;
	if (r->printed < 3) {
		r->printed++;
		fprintf(stderr, "FAIL %s: x bits=0x%08llx\n", what,
			(unsigned long long)pat);
	}
}

static void *worker(void *arg)
{
	struct result *r = arg;

	for (uint64_t p = r->lo; p < r->hi; p++) {
		uint32_t bits = (uint32_t)p;
		uint32_t ax = bits & 0x7fffffffu;
		float x = bf(bits);
		float ce = expf(x);
		float ct = tanhf(x);
		uint32_t be = fb(ce), bt = fb(ct);
		uint32_t expf_bits = (ax >> 23) & 0xff;

		if (expf_bits == 0xff) {
			/* Inf or NaN inputs. */
			int is_nan = (ax & 0x7fffffu) != 0;
			if (is_nan) {
				if ((be & 0x7f800000u) != 0x7f800000u
				    || (be & 0x7fffffu) == 0
				    || !(be & 0x400000u))
					note_bad(r, p, "expf NaN");
				if ((bt & 0x7f800000u) != 0x7f800000u
				    || (bt & 0x7fffffu) == 0
				    || !(bt & 0x400000u))
					note_bad(r, p, "tanhf NaN");
			} else {
				/* +-Inf */
				if (bits & 0x80000000u) {
					if (be != 0)
						note_bad(r, p, "expf(-Inf)");
				} else if (be != 0x7f800000u) {
					note_bad(r, p, "expf(+Inf)");
				}
				if (bt != ((bits & 0x80000000u) | 0x3f800000u))
					note_bad(r, p, "tanhf(Inf)");
			}
			continue;
		}

		if (ax == 0) {
			/* +-0 */
			if (be != 0x3f800000u)
				note_bad(r, p, "expf(+-0)");
			if (bt != bits)
				note_bad(r, p, "tanhf(+-0) sign");
			continue;
		}

		/* Finite nonzero: compare against double reference. */
		{
			double xd = (double)x;
			double exact_e = exp(xd);
			double exact_t = tanh(xd);
			float want_e = (float)exact_e;
			float want_t = (float)exact_t;
			double err;

			if (isinf(want_e)) {
				if (!isinf(ce))
					note_bad(r, p, "expf overflow");
			} else {
				err = fabs((double)ce - exact_e)
					/ ulp_of(want_e);
				if (err > r->max_e) {
					r->max_e = err;
					r->argmax_e = p;
				}
				if (err >= 1.0)
					note_bad(r, p, "expf ULP>=1");
				if (be != fb(want_e))
					r->misround_e++;
			}

			err = fabs((double)ct - exact_t) / ulp_of(want_t);
			if (err > r->max_t) {
				r->max_t = err;
				r->argmax_t = p;
			}
			if (err >= 1.0)
				note_bad(r, p, "tanhf ULP>=1");
			if (bt != fb(want_t))
				r->misround_t++;
		}
	}
	return NULL;
}

int main(void)
{
	long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
	const char *env = getenv("STRESS_MATH_THREADS");
	int nthreads = ncpu > 0 ? (int)ncpu : 1;
	struct result *res;
	pthread_t *th;
	const uint64_t total = 1ULL << 32;
	uint64_t chunk;
	int rc = 0;

	if (env) {
		int v = atoi(env);
		if (v > 0)
			nthreads = v;
	}
	if (nthreads > 64)
		nthreads = 64;

	res = calloc((size_t)nthreads, sizeof(*res));
	th = calloc((size_t)nthreads, sizeof(*th));
	if (!res || !th) {
		fprintf(stderr, "allocation failure\n");
		return 1;
	}
	chunk = total / (uint64_t)nthreads;
	for (int i = 0; i < nthreads; i++) {
		res[i].lo = (uint64_t)i * chunk;
		res[i].hi = (i == nthreads - 1) ? total
						: (uint64_t)(i + 1) * chunk;
		if (pthread_create(&th[i], NULL, worker, &res[i]) != 0) {
			fprintf(stderr, "pthread_create failed\n");
			return 1;
		}
	}
	for (int i = 0; i < nthreads; i++)
		pthread_join(th[i], NULL);

	{
		struct result tot = { 0 };
		double max_e = 0, max_t = 0;
		uint64_t arg_e = 0, arg_t = 0;

		for (int i = 0; i < nthreads; i++) {
		tot.bad += res[i].bad;
			tot.misround_e += res[i].misround_e;
			tot.misround_t += res[i].misround_t;
			if (res[i].max_e > max_e) {
				max_e = res[i].max_e;
				arg_e = res[i].argmax_e;
			}
			if (res[i].max_t > max_t) {
				max_t = res[i].max_t;
				arg_t = res[i].argmax_t;
			}
		}

		printf("checked %llu float bit patterns with %d threads\n",
		       (unsigned long long)total, nthreads);
		printf("expf:  max ULP = %.6f at x bits=0x%08llx (x=%.9g), misrounded vs double ref: %llu\n",
		       max_e, (unsigned long long)arg_e,
		       (double)bf((uint32_t)arg_e),
		       (unsigned long long)tot.misround_e);
		printf("tanhf: max ULP = %.6f at x bits=0x%08llx (x=%.9g), misrounded vs double ref: %llu\n",
		       max_t, (unsigned long long)arg_t,
		       (double)bf((uint32_t)arg_t),
		       (unsigned long long)tot.misround_t);
		printf("failures (ULP>=1 or special values): %llu\n",
		       (unsigned long long)tot.bad);

		if (tot.bad || max_e >= 1.0 || max_t >= 1.0) {
			printf("FAIL\n");
			rc = 1;
		} else {
			printf("PASS: max ULP < 1.0 for both expf and tanhf over all 2^32 float patterns\n");
		}
	}
	free(res);
	free(th);
	return rc;
}
