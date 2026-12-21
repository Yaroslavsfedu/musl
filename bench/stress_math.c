/*
 * stress_math.c - exhaustive ULP verifier for the float math
 * functions with x86_64 asm implementations (expf, tanhf,
 * logf, sinf, cosf, sincosf).
 *
 * Iterates over ALL 2^32 float bit patterns, computes the
 * functions under test and compares them against high-precision
 * references:
 *   expf/tanhf: exp/tanh in double (as before),
 *   logf:       logl in long double,
 *   sinf/cosf/sincosf: exact argument reduction modulo pi/2
 *               (the float mantissa times a 512-bit fixed-point
 *               2/pi gives the quadrant n and the remainder r
 *               to ~100 bits for every finite input, including
 *               |x| up to 3.4e38 where long double is far too
 *               coarse), then sin/cos of r by Taylor series in
 *               double-double arithmetic (~106-bit significand).
 * For finite results the error is measured in float ULPs as
 * |result - exact| / ulp_float(exact).  The test passes iff the
 * maximum error over all patterns is < 1.0 ULP for every
 * function (both sincosf outputs included) and the IEEE-754
 * special cases hold: quiet NaN propagation, and per function
 *   expf:  +Inf -> +Inf, -Inf -> +0, +-0 -> 1
 *   tanhf: +-Inf -> +-1, -0 -> -0 (sign preserved)
 *   logf:  +Inf -> +Inf, +-0 -> -Inf, x < 0 -> NaN
 *   sinf:  +-0 -> +-0 (sign preserved), +-Inf/NaN -> NaN
 *   cosf:  +-0 -> 1, +-Inf/NaN -> NaN
 *   sincosf: combined sinf/cosf behaviour for both outputs.
 *
 * Link against the musl build under test, e.g.:
 *   <prefix>/bin/musl-gcc -O2 -static -pthread \
 *       -o stress_math bench/stress_math.c
 * (plain host gcc also works, e.g. to test standalone asm
 * objects with renamed symbols via -DSTRESS_MATH_RENAME plus
 * the renamed .o files, the stock __rem_pio2f/__rem_pio2_large
 * objects and __math_invalidf/__math_divzerof stubs, -lm
 * -pthread).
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
/* Standalone-asm mode: test tm_* instead of the libm functions.
 * Done after the headers because glibc's mathcalls.h builds the
 * declarations from macros that a command-line -D would corrupt. */
float tm_expf(float);
float tm_tanhf(float);
float tm_logf(float);
float tm_sinf(float);
float tm_cosf(float);
void tm_sincosf(float, float *, float *);
#define expf tm_expf
#define tanhf tm_tanhf
#define logf tm_logf
#define sinf tm_sinf
#define cosf tm_cosf
#define sincosf tm_sincosf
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

static int is_qnan_bits(uint32_t b)
{
	return (b & 0x7f800000u) == 0x7f800000u
	    && (b & 0x7fffffu) != 0 && (b & 0x400000u) != 0;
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

/* ---------- double-double arithmetic (reference only) ---------- */

typedef struct { double hi, lo; } dd_t;

static dd_t dd_from_bits(uint64_t h, uint64_t l)
{
	dd_t d;
	memcpy(&d.hi, &h, 8);
	memcpy(&d.lo, &l, 8);
	return d;
}

static dd_t two_sum(double a, double b)
{
	double s = a + b;
	double bb = s - a;
	double e = (a - (s - bb)) + (b - bb);
	dd_t d = { s, e };
	return d;
}

static dd_t quick_two_sum(double a, double b)	/* |a| >= |b| */
{
	double s = a + b;
	double e = b - (s - a);
	dd_t d = { s, e };
	return d;
}

static dd_t dd_add(dd_t a, dd_t b)
{
	dd_t s = two_sum(a.hi, b.hi);
	double e = s.lo + (a.lo + b.lo);
	return quick_two_sum(s.hi, e);
}

static dd_t dd_mul(dd_t a, dd_t b)
{
	double p = a.hi * b.hi;
	double e = fma(a.hi, b.hi, -p);
	e += a.hi * b.lo + a.lo * b.hi;
	return quick_two_sum(p, e);
}

static dd_t dd_neg(dd_t a)
{
	dd_t d = { -a.hi, -a.lo };
	return d;
}

/* Taylor coefficients (-1)^k/(2k+1)! and (-1)^k/(2k)! as
 * double-double (bits), enough for |r| <= pi/4 to < 2^-110. */
static const uint64_t SIN_COEFF_BITS[15][2] = {
	{0x3ff0000000000000ULL, 0x0000000000000000ULL},
	{0xbfc5555555555555ULL, 0xbc65555555555555ULL},
	{0x3f81111111111111ULL, 0x3c01111111111111ULL},
	{0xbf2a01a01a01a01aULL, 0xbb6a01a01a01a01aULL},
	{0x3ec71de3a556c734ULL, 0xbb6c154f8ddc6c00ULL},
	{0xbe5ae64567f544e4ULL, 0x3afc062e06d1f209ULL},
	{0x3de6124613a86d09ULL, 0x3a8f28e0cc748ebeULL},
	{0xbd6ae7f3e733b81fULL, 0xb9e1d8656b0ee8cbULL},
	{0x3ce952c77030ad4aULL, 0x398ac981465ddc6cULL},
	{0xbc62f49b46814157ULL, 0xb8f2650f61dbdcb4ULL},
	{0x3bd71b8ef6dcf572ULL, 0xb87d043ae40c4647ULL},
	{0xbb4761b41316381aULL, 0x37d3423c7d91404fULL},
	{0x3ab3f3ccdd165fa9ULL, 0xb7458ddadf344487ULL},
	{0xba1d1ab1c2dccea3ULL, 0xb6a054d0c78aea14ULL},
	{0x398259f98b4358adULL, 0x362eaf8c39dd9bc5ULL},
};
static const uint64_t COS_COEFF_BITS[15][2] = {
	{0x3ff0000000000000ULL, 0x0000000000000000ULL},
	{0xbfe0000000000000ULL, 0x0000000000000000ULL},
	{0x3fa5555555555555ULL, 0x3c45555555555555ULL},
	{0xbf56c16c16c16c17ULL, 0x3bef49f49f49f49fULL},
	{0x3efa01a01a01a01aULL, 0x3b3a01a01a01a01aULL},
	{0xbe927e4fb7789f5cULL, 0xbb3cbbc05b4fa99aULL},
	{0x3e21eed8eff8d898ULL, 0xbac2aec959e14c06ULL},
	{0xbda93974a8c07c9dULL, 0xba305d6f8a2efd1fULL},
	{0x3d2ae7f3e733b81fULL, 0x39a1d8656b0ee8cbULL},
	{0xbca6827863b97d97ULL, 0xb94eec01221a8b0bULL},
	{0x3c1e542ba4020225ULL, 0x387ea72b4afe3c2fULL},
	{0xbb90ce396db7f853ULL, 0x383aebcdbd20331cULL},
	{0x3aff2cf01972f578ULL, 0xb789ada5fcc1ab14ULL},
	{0xba688e85fc6a4e5aULL, 0x37071c37ebd16540ULL},
	{0x39d0a18a2635085dULL, 0x366b9e2e28e1aa54ULL},
};
static dd_t SIN_C[15], COS_C[15];

/* floor(2/pi * 2^512), little-endian limbs. */
static const uint64_t C2PI_LIMBS[8] = {
	0xe96ebdeafd6ebe0bULL,
	0xc46b62dc20807ae7ULL,
	0x4214533430a15cb6ULL,
	0x9e9289f90cb76c7dULL,
	0xfe5163abdebbc566ULL,
	0xdb6295993c439041ULL,
	0xfc2757d1f534ddc0ULL,
	0xa2f9836e4e441529ULL,
};

#define NLIMB 10

static void shr_bits(const uint64_t *in, int shift, uint64_t *out)
{
	int ws = shift >> 6, bs = shift & 63;
	int i, src;
	for (i = 0; i < NLIMB; i++) {
		uint64_t v = 0;
		src = i + ws;
		if (src < NLIMB)
			v = in[src] >> bs;
		if (bs && src + 1 < NLIMB)
			v |= in[src + 1] << (64 - bs);
		out[i] = v;
	}
}

static void shl_bits(const uint64_t *in, int shift, uint64_t *out)
{
	int ws = shift >> 6, bs = shift & 63;
	int i, src;
	for (i = NLIMB - 1; i >= 0; i--) {
		uint64_t v = 0;
		src = i - ws;
		if (src >= 0)
			v = in[src] << bs;
		if (bs && src - 1 >= 0)
			v |= in[src - 1] >> (64 - bs);
		out[i] = v;
	}
}

/* out = a - b, assumes a >= b */
static void sub_limbs(const uint64_t *a, const uint64_t *b, uint64_t *out)
{
	uint64_t borrow = 0;
	int i;
	for (i = 0; i < NLIMB; i++) {
		uint64_t t = a[i] - borrow;
		uint64_t nb = (t > a[i]);
		uint64_t r = t - b[i];
		nb |= (r > t);
		out[i] = r;
		borrow = nb;
	}
}

static int top_bit(const uint64_t *w)
{
	int i;
	for (i = NLIMB - 1; i >= 0; i--)
		if (w[i])
			return i * 64 + 63 - __builtin_clzll(w[i]);
	return -1;
}

/* bits [lo, lo+53) of w (w must have NLIMB limbs, zero-padded) */
static uint64_t get_bits53(const uint64_t *w, int lo)
{
	int wi = lo >> 6, bi = lo & 63;
	uint64_t v = w[wi] >> bi;
	if (bi)
		v |= w[wi + 1] << (64 - bi);
	return v & 0x1fffffffffffffULL;
}

/*
 * Exact sin/cos of the finite float with bit pattern `bits`,
 * as double-double values (~2^-100 absolute accuracy).
 * Reduction: with |x| = m * 2^(E-150) (m the 24-bit significand),
 * t = |x| * (2/pi) = P * 2^(E-662) for the integer
 * P = m * floor(2/pi * 2^512); n = round(t) (half up) and the
 * fraction frac = t - n in [-1/2, 1/2] come from limb shifts;
 * r = frac * (pi/2) in double-double (|r| <= pi/4).
 */
static void ref_sincos(uint32_t bits, dd_t *sn, dd_t *cs)
{
	uint32_t ax = bits & 0x7fffffffu;
	int neg = (int)(bits >> 31);
	int E = (int)((ax >> 23) & 0xff);
	dd_t r, t, sinp, cosp, sinr, cosr, s, c;
	uint64_t P[NLIMB] = { 0 }, nn[NLIMB], ns[NLIMB], D[NLIMB];
	unsigned __int128 carry = 0;
	uint32_t m;
	int S, rb, fsign, hb, q, k, i;
	double d1 = 0, d2 = 0;
	dd_t frac, pio2;

	if (E == 0) {
		/* Subnormal (or zero, handled by caller): sin(x) = x
		 * and cos(x) = 1 far below double-double precision. */
		double xa = (double)bf(ax);
		sn->hi = neg ? -xa : xa;
		sn->lo = 0;
		cs->hi = 1.0;
		cs->lo = 0;
		return;
	}

	m = (ax & 0x7fffffu) | 0x800000u;
	for (i = 0; i < 8; i++) {
		unsigned __int128 cur =
			(unsigned __int128)m * C2PI_LIMBS[i] + carry;
		P[i] = (uint64_t)cur;
		carry = cur >> 64;
	}
	P[8] = (uint64_t)carry;

	S = 662 - E;			/* in [408, 661] */
	shr_bits(P, S, nn);
	rb = (int)((P[(S - 1) >> 6] >> ((S - 1) & 63)) & 1);
	if (rb) {
		for (i = 0; i < NLIMB; i++)
			if (++nn[i])
				break;
		shl_bits(nn, S, ns);
		sub_limbs(ns, P, D);
		fsign = -1;
	} else {
		shl_bits(nn, S, ns);
		sub_limbs(P, ns, D);
		fsign = 1;
	}

	hb = top_bit(D);
	if (hb >= 0) {
		if (hb < 53) {
			d1 = ldexp((double)D[0], E - 662);
		} else {
			d1 = ldexp((double)get_bits53(D, hb - 52),
				   hb + E - 662 - 52);
			if (hb <= 105) {
				int cnt = hb - 52;
				uint64_t lo = get_bits53(D, 0)
					& ((1ULL << cnt) - 1);
				d2 = ldexp((double)lo, E - 662);
			} else {
				d2 = ldexp((double)get_bits53(D, hb - 105),
					   hb + E - 662 - 105);
			}
		}
	}
	frac.hi = fsign * d1;
	frac.lo = fsign * d2;

	pio2 = dd_from_bits(0x3ff921fb54442d18ULL, 0x3c91a62633145c07ULL);
	r = dd_mul(frac, pio2);
	t = dd_mul(r, r);

	sinp = SIN_C[14];
	for (k = 13; k >= 0; k--)
		sinp = dd_add(dd_mul(sinp, t), SIN_C[k]);
	cosp = COS_C[14];
	for (k = 13; k >= 0; k--)
		cosp = dd_add(dd_mul(cosp, t), COS_C[k]);

	sinr = dd_mul(r, sinp);
	cosr = cosp;

	q = (int)(nn[0] & 3);
	switch (q) {
	case 0: s = sinr;          c = cosr;          break;
	case 1: s = cosr;          c = dd_neg(sinr);  break;
	case 2: s = dd_neg(sinr);  c = dd_neg(cosr);  break;
	default: s = dd_neg(cosr); c = sinr;          break;
	}
	if (neg)
		s = dd_neg(s);
	*sn = s;
	*cs = c;
}

/* |got - exact_dd| / ulp(float(exact_dd)) */
static double err_vs_dd(float got, dd_t ex)
{
	float want = (float)(ex.hi + ex.lo);
	double diff = ((double)got - ex.hi) - ex.lo;
	return fabs(diff) / ulp_of(want);
}

struct result {
	uint64_t lo, hi;		/* pattern range [lo, hi) */
	double max_e, max_t, max_l;	/* max ULP error */
	double max_s, max_c;		/* sinf, cosf */
	double max_ss, max_sc;		/* sincosf sin/cos outputs */
	uint64_t argmax_e, argmax_t, argmax_l;
	uint64_t argmax_s, argmax_c, argmax_ss, argmax_sc;
	uint64_t bad;			/* failures (>= 1 ULP or special) */
	uint64_t mis_e, mis_t, mis_l;	/* != correctly rounded float */
	uint64_t mis_s, mis_c, mis_ss, mis_sc;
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

#define TRACK(maxf, argf, err, p) do { \
	if ((err) > r->max_##maxf) { \
		r->max_##maxf = (err); \
		r->argmax_##maxf = (p); \
	} \
	if ((err) >= 1.0) \
		note_bad(r, (p), #maxf " ULP>=1"); \
} while (0)

static void *worker(void *arg)
{
	struct result *r = arg;

	for (uint64_t p = r->lo; p < r->hi; p++) {
		uint32_t bits = (uint32_t)p;
		uint32_t ax = bits & 0x7fffffffu;
		uint32_t neg = bits & 0x80000000u;
		float x = bf(bits);
		float ce = expf(x);
		float ct = tanhf(x);
		float cl = logf(x);
		float cs2 = sinf(x);
		float cc2 = cosf(x);
		float scs, scc;
		uint32_t be = fb(ce), bt = fb(ct), bl = fb(cl);
		uint32_t bs = fb(cs2), bc = fb(cc2);
		uint32_t expf_bits = (ax >> 23) & 0xff;

		sincosf(x, &scs, &scc);

		if (expf_bits == 0xff) {
			/* Inf or NaN inputs. */
			int is_nan = (ax & 0x7fffffu) != 0;
			if (is_nan) {
				if (!is_qnan_bits(be))
					note_bad(r, p, "expf NaN");
				if (!is_qnan_bits(bt))
					note_bad(r, p, "tanhf NaN");
				if (!is_qnan_bits(bl))
					note_bad(r, p, "logf NaN");
				if (!is_qnan_bits(bs))
					note_bad(r, p, "sinf NaN");
				if (!is_qnan_bits(bc))
					note_bad(r, p, "cosf NaN");
				if (!is_qnan_bits(fb(scs))
				    || !is_qnan_bits(fb(scc)))
					note_bad(r, p, "sincosf NaN");
			} else {
				/* +-Inf */
				if (neg) {
					if (be != 0)
						note_bad(r, p, "expf(-Inf)");
					if (!is_qnan_bits(bl))
						note_bad(r, p, "logf(-Inf)");
				} else {
					if (be != 0x7f800000u)
						note_bad(r, p, "expf(+Inf)");
					if (bl != 0x7f800000u)
						note_bad(r, p, "logf(+Inf)");
				}
				if (bt != (neg | 0x3f800000u))
					note_bad(r, p, "tanhf(Inf)");
				if (!is_qnan_bits(bs))
					note_bad(r, p, "sinf(Inf)");
				if (!is_qnan_bits(bc))
					note_bad(r, p, "cosf(Inf)");
				if (!is_qnan_bits(fb(scs))
				    || !is_qnan_bits(fb(scc)))
					note_bad(r, p, "sincosf(Inf)");
			}
			continue;
		}

		if (ax == 0) {
			/* +-0 */
			if (be != 0x3f800000u)
				note_bad(r, p, "expf(+-0)");
			if (bt != bits)
				note_bad(r, p, "tanhf(+-0) sign");
			if (bl != 0xff800000u)
				note_bad(r, p, "logf(+-0)");
			if (bs != bits)
				note_bad(r, p, "sinf(+-0) sign");
			if (bc != 0x3f800000u)
				note_bad(r, p, "cosf(+-0)");
			if (fb(scs) != bits || fb(scc) != 0x3f800000u)
				note_bad(r, p, "sincosf(+-0)");
			continue;
		}

		/* Finite nonzero. */
		if (neg && !is_qnan_bits(bl))
			note_bad(r, p, "logf(negative)");

		/* expf/tanhf against double reference. */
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
				TRACK(e, e, err, p);
				if (be != fb(want_e))
					r->mis_e++;
			}

			err = fabs((double)ct - exact_t) / ulp_of(want_t);
			TRACK(t, t, err, p);
			if (bt != fb(want_t))
				r->mis_t++;
		}

		/* logf against long double reference (positive x). */
		if (!neg) {
			long double exact_l = logl((long double)x);
			float want_l = (float)exact_l;
			double err = (double)(fabsl((long double)cl
					- exact_l) / (long double)ulp_of(want_l));
			TRACK(l, l, err, p);
			if (bl != fb(want_l))
				r->mis_l++;
		}

		/* sinf/cosf/sincosf against the exact reference. */
		{
			dd_t ex_s, ex_c;
			double err;
			ref_sincos(bits, &ex_s, &ex_c);

			err = err_vs_dd(cs2, ex_s);
			TRACK(s, s, err, p);
			if (bs != fb((float)(ex_s.hi + ex_s.lo)))
				r->mis_s++;

			err = err_vs_dd(cc2, ex_c);
			TRACK(c, c, err, p);
			if (bc != fb((float)(ex_c.hi + ex_c.lo)))
				r->mis_c++;

			err = err_vs_dd(scs, ex_s);
			TRACK(ss, ss, err, p);
			if (fb(scs) != fb((float)(ex_s.hi + ex_s.lo)))
				r->mis_ss++;

			err = err_vs_dd(scc, ex_c);
			TRACK(sc, sc, err, p);
			if (fb(scc) != fb((float)(ex_c.hi + ex_c.lo)))
				r->mis_sc++;
		}
	}
	return NULL;
}

static void print_line(const char *name, double mx, uint64_t arg,
		       uint64_t mis)
{
	printf("%-8s max ULP = %.6f at x bits=0x%08llx (x=%.9g), "
	       "misrounded vs ref: %llu\n",
	       name, mx, (unsigned long long)arg,
	       (double)bf((uint32_t)arg),
	       (unsigned long long)mis);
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
	int rc = 0, i, k;

	if (env) {
		int v = atoi(env);
		if (v > 0)
			nthreads = v;
	}
	if (nthreads > 64)
		nthreads = 64;

	for (k = 0; k < 15; k++) {
		SIN_C[k] = dd_from_bits(SIN_COEFF_BITS[k][0],
					SIN_COEFF_BITS[k][1]);
		COS_C[k] = dd_from_bits(COS_COEFF_BITS[k][0],
					COS_COEFF_BITS[k][1]);
	}

	res = calloc((size_t)nthreads, sizeof(*res));
	th = calloc((size_t)nthreads, sizeof(*th));
	if (!res || !th) {
		fprintf(stderr, "allocation failure\n");
		return 1;
	}
	chunk = total / (uint64_t)nthreads;
	for (i = 0; i < nthreads; i++) {
		res[i].lo = (uint64_t)i * chunk;
		res[i].hi = (i == nthreads - 1) ? total
						: (uint64_t)(i + 1) * chunk;
		if (pthread_create(&th[i], NULL, worker, &res[i]) != 0) {
			fprintf(stderr, "pthread_create failed\n");
			return 1;
		}
	}
	for (i = 0; i < nthreads; i++)
		pthread_join(th[i], NULL);

	{
		struct result tot = { 0 };
		double max_e = 0, max_t = 0, max_l = 0;
		double max_s = 0, max_c = 0, max_ss = 0, max_sc = 0;
		uint64_t arg_e = 0, arg_t = 0, arg_l = 0;
		uint64_t arg_s = 0, arg_c = 0, arg_ss = 0, arg_sc = 0;

		for (i = 0; i < nthreads; i++) {
			tot.bad += res[i].bad;
			tot.mis_e += res[i].mis_e;
			tot.mis_t += res[i].mis_t;
			tot.mis_l += res[i].mis_l;
			tot.mis_s += res[i].mis_s;
			tot.mis_c += res[i].mis_c;
			tot.mis_ss += res[i].mis_ss;
			tot.mis_sc += res[i].mis_sc;
#define MERGE(f) do { \
			if (res[i].max_##f > max_##f) { \
				max_##f = res[i].max_##f; \
				arg_##f = res[i].argmax_##f; \
			} \
		} while (0)
			MERGE(e); MERGE(t); MERGE(l);
			MERGE(s); MERGE(c); MERGE(ss); MERGE(sc);
#undef MERGE
		}

		printf("checked %llu float bit patterns with %d threads\n",
		       (unsigned long long)total, nthreads);
		print_line("expf", max_e, arg_e, tot.mis_e);
		print_line("tanhf", max_t, arg_t, tot.mis_t);
		print_line("logf", max_l, arg_l, tot.mis_l);
		print_line("sinf", max_s, arg_s, tot.mis_s);
		print_line("cosf", max_c, arg_c, tot.mis_c);
		print_line("sincosf(s)", max_ss, arg_ss, tot.mis_ss);
		print_line("sincosf(c)", max_sc, arg_sc, tot.mis_sc);
		printf("failures (ULP>=1 or special values): %llu\n",
		       (unsigned long long)tot.bad);

		if (tot.bad || max_e >= 1.0 || max_t >= 1.0 || max_l >= 1.0
		    || max_s >= 1.0 || max_c >= 1.0 || max_ss >= 1.0
		    || max_sc >= 1.0) {
			printf("FAIL\n");
			rc = 1;
		} else {
			printf("PASS: max ULP < 1.0 for expf, tanhf, logf, "
			       "sinf, cosf and both sincosf outputs "
			       "over all 2^32 float patterns\n");
		}
	}
	free(res);
	free(th);
	return rc;
}
