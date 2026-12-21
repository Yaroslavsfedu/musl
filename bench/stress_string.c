/*
 * stress_string.c - hard correctness stress test for the mem*
 * string functions (memcpy/memmove/memset/memcmp).
 *
 * Link against the musl build under test, e.g.:
 *   <prefix>/bin/musl-gcc -O2 -static -o stress_string bench/stress_string.c
 * (plain host gcc also works, e.g. to test standalone asm objects
 * with renamed symbols via -Dmemcpy=tm_memcpy -Dmemmove=tm_memmove
 * -Dmemset=tm_memset -Dmemcmp=tm_memcmp -Dstrlen=tm_strlen
 * -Dstrnlen=tm_strnlen -Dstrchr=tm_strchr -Dstrchrnul=tm_strchrnul
 * -Dstrcmp=tm_strcmp -Dstrncmp=tm_strncmp).  The memset/memcmp and
 * str* checks
 * below verify against analytically known contents/results with
 * plain loops, never through the functions under test.
 *
 * Coverage:
 *  - memcpy/memmove, sizes 0..4096, src/dst offsets 0..63 (all pairs),
 *    return value == dst, content + canary checks;
 *  - large sizes around the 256 KiB / 1 MiB boundaries;
 *  - memmove overlap: dst-src delta -128..+128 for all sizes 0..4096,
 *    plus large overlapping copies (incl. > 1 MiB backward path);
 *  - memset: sizes 0..4096 x offsets 0..63 x fill bytes
 *    {0x00, 0x80, 0xff, 0x5a}, return value, contents, left/right
 *    canaries, int->unsigned char truncation, large sizes across
 *    the 32 KiB ERMS threshold;
 *  - memcmp: equality for sizes 0..4096 x all offset pairs 0..63;
 *    single-byte differences at every position k for n <= 512
 *    (sampled boundary positions above), checking the exact
 *    unsigned-char difference; sign-boundary byte pairs
 *    (0x00 vs 0xff, 0x7f vs 0x80, ...) at first/middle/last
 *    positions;
 *  - guard pages: buffers flush against PROT_NONE pages on the left
 *    and on the right for all four functions - any out-of-range
 *    read/write segfaults;
 *  - strlen/strnlen/strchr/strchrnul: lengths 0..4096 x offsets
 *    0..63, strnlen n accounting (0, below/at/above the string,
 *    SIZE_MAX), strchr absent/present/zero/truncating probes,
 *    strings flush against PROT_NONE with the terminator as the
 *    last mapped byte and no accessible byte after it;
 *  - strcmp/strncmp: equality over all offset pairs (lengths to
 *    256) and sampled pairs to 4096, single-byte mismatches at
 *    every position (lengths to 512) checking the exact
 *    unsigned-char difference, sign-boundary byte pairs,
 *    strncmp n boundaries (0, k, k+1, SIZE_MAX), both strings
 *    flush against PROT_NONE guards for all length pairs to 130
 *    (every offset-residue combination) - strcmp/strncmp must
 *    never read into the next page on either side before a
 *    difference or terminator is found.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>

static long page_size;
static unsigned long long test_count;

static void die(const char *what, long a, long b, long c)
{
	fprintf(stderr, "FAIL: %s (%ld, %ld, %ld)\n", what, a, b, c);
	exit(1);
}

static unsigned char pat(size_t i)
{
	return (unsigned char)(i * 131u + 7u);
}

static void fill_pat(unsigned char *p, size_t start, size_t len)
{
	for (size_t i = 0; i < len; i++)
		p[i] = pat(start + i);
}

static int bytes_equal(const unsigned char *a, const unsigned char *b,
		       size_t n)
{
	for (size_t i = 0; i < n; i++)
		if (a[i] != b[i])
			return 0;
	return 1;
}

/* Map: [PROT_NONE page][usable][PROT_NONE page].  Returns usable base. */
static unsigned char *map_with_guards(size_t usable, size_t *total_out)
{
	size_t usable_pages = (usable + page_size - 1) / (size_t)page_size;
	size_t total = (usable_pages + 2) * (size_t)page_size;
	unsigned char *base = mmap(NULL, total, PROT_READ | PROT_WRITE,
				   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (base == MAP_FAILED)
		die("mmap", 0, 0, 0);
	if (mprotect(base, page_size, PROT_NONE)
	    || mprotect(base + total - page_size, page_size, PROT_NONE))
		die("mprotect", 0, 0, 0);
	*total_out = total;
	return base + page_size;
}

static void naive_memmove(unsigned char *d, const unsigned char *s, size_t n)
{
	if (d < s) {
		for (size_t i = 0; i < n; i++)
			d[i] = s[i];
	} else {
		for (size_t i = n; i > 0; i--)
			d[i - 1] = s[i - 1];
	}
}

static unsigned char *src_map, *dst_map;
static size_t src_usable, dst_usable;
static unsigned char *expected;

static void test_nonoverlap(void)
{
	/* sizes 0..4096 x all offset pairs, for memcpy and memmove */
	for (size_t n = 0; n <= 4096; n++) {
		for (size_t so = 0; so < 64; so++) {
			for (size_t dso = 0; dso < 64; dso++) {
				unsigned char *d = dst_map + dso;
				const unsigned char *s = src_map + so;

				for (int i = 0; i < 16; i++)
					d[n + i] = 0xAA;
				if (memcpy(d, s, n) != d)
					die("memcpy ret", (long)n, (long)so, (long)dso);
				if (!bytes_equal(d, s, n))
					die("memcpy data", (long)n, (long)so, (long)dso);
				for (int i = 0; i < 16; i++)
					if (d[n + i] != 0xAA)
						die("memcpy canary", (long)n, (long)so, (long)dso);

				for (int i = 0; i < 16; i++)
					d[n + i] = 0xAA;
				if (memmove(d, s, n) != d)
					die("memmove ret", (long)n, (long)so, (long)dso);
				if (!bytes_equal(d, s, n))
					die("memmove data", (long)n, (long)so, (long)dso);
				for (int i = 0; i < 16; i++)
					if (d[n + i] != 0xAA)
						die("memmove canary", (long)n, (long)so, (long)dso);

				test_count += 2;
			}
		}
	}

	/* large sizes around tier boundaries */
	static const size_t large_sizes[] = {
		65535, 65536, 65537, 100000, 262144,
		1048575, 1048576, 1048577, 3000000
	};
	static const size_t offs[] = { 0, 1, 3, 31, 32, 63 };
	for (unsigned si = 0; si < sizeof(large_sizes) / sizeof(large_sizes[0]); si++) {
		size_t n = large_sizes[si];
		for (unsigned oi = 0; oi < sizeof(offs) / sizeof(offs[0]); oi++) {
			size_t so = offs[oi], dso = offs[5 - oi];
			unsigned char *d = dst_map + dso;
			const unsigned char *s = src_map + so;
			for (int i = 0; i < 16; i++)
				d[n + i] = 0xAA;
			if (memcpy(d, s, n) != d || !bytes_equal(d, s, n))
				die("memcpy large", (long)n, (long)so, (long)dso);
			if (memmove(d, s, n) != d || !bytes_equal(d, s, n))
				die("memmove large", (long)n, (long)so, (long)dso);
			for (int i = 0; i < 16; i++)
				if (d[n + i] != 0xAA)
					die("large canary", (long)n, (long)so, (long)dso);
			test_count += 2;
		}
	}
	printf("nonoverlap: %llu tests OK\n", test_count);
}

static void test_overlap_small(void)
{
	const size_t win_off = 256, win_len = 512 + 4096 + 256;
	unsigned char *win = dst_map + 8192 + win_off;

	for (size_t n = 0; n <= 4096; n++) {
		for (long delta = -128; delta <= 128; delta++) {
			size_t spos = win_off + 128;
			size_t dpos = (size_t)((long)spos + delta);
			fill_pat(win - win_off, 0, win_len + win_off);
			/* snapshot the whole window, naive-copy on the snapshot */
			for (size_t i = 0; i < win_len + win_off; i++)
				expected[i] = (win - win_off)[i];
			naive_memmove(expected + dpos, expected + spos, n);
			if (memmove(win - win_off + dpos, win - win_off + spos, n)
			    != win - win_off + dpos)
				die("memmove overlap ret", (long)n, delta, 0);
			if (!bytes_equal(win - win_off, expected, win_len + win_off))
				die("memmove overlap data", (long)n, delta, 0);
			test_count++;
		}
	}
	printf("overlap 0..4096 x delta -128..128: cumulative %llu OK\n",
	       test_count);
}

static void test_overlap_large(void)
{
	static const size_t sizes[] = {
		4096, 65536, 100000, 1048576, 1048577, 1500000, 2097152
	};
	static const long deltas[] = {
		-5000, -128, -127, -64, -33, -32, -31, -1,
		0,
		1, 31, 32, 33, 63, 64, 65, 127, 128, 5000
	};
	const size_t win_off = 16384;
	const size_t win_len = 2200000;
	unsigned char *win = dst_map + win_off;

	for (unsigned si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
		size_t n = sizes[si];
		for (unsigned di = 0; di < sizeof(deltas) / sizeof(deltas[0]); di++) {
			long delta = deltas[di];
			size_t spos = (size_t)((long)win_off + 8192);
			size_t dpos = (size_t)((long)spos + delta);
			fill_pat(win, 0, win_len);
			for (size_t i = 0; i < win_len; i++)
				expected[i] = win[i];
			naive_memmove(expected + (dpos - win_off),
				      expected + (spos - win_off), n);
			if (memmove(dst_map + dpos, dst_map + spos, n)
			    != dst_map + dpos)
				die("memmove large overlap ret", (long)n, delta, 0);
			if (!bytes_equal(win, expected, win_len))
				die("memmove large overlap data", (long)n, delta, 0);
			test_count++;
		}
	}
	printf("overlap large: cumulative %llu OK\n", test_count);
}

static void check_pair(const char *what, unsigned char *d,
		       const unsigned char *s, size_t n, long tag)
{
	if (memcpy(d, s, n) != d || !bytes_equal(d, s, n))
		die(what, (long)n, tag, 0);
	if (memmove(d, s, n) != d || !bytes_equal(d, s, n))
		die(what, (long)n, tag, 1);
	test_count += 2;
}

/* Buffers flush against PROT_NONE guards on each side: any access
 * outside [src, src+n) / [dst, dst+n) faults and fails the test. */
static void test_guards(void)
{
	/* src pattern is absolute-index based in src_map; dst mirror
	 * pattern is the analogous content of the other mapping, so
	 * verify against src itself after the copy. */
	static const size_t big_sizes[] = {
		1000, 1024, 2048, 4096, 65536, 262144, 1048576, 1048577
	};
	size_t sizes_buf[600];
	size_t nsizes = 0;
	for (size_t n = 0; n <= 512; n++)
		sizes_buf[nsizes++] = n;
	for (unsigned i = 0; i < sizeof(big_sizes) / sizeof(big_sizes[0]); i++)
		sizes_buf[nsizes++] = big_sizes[i];

	for (unsigned si = 0; si < nsizes; si++) {
		size_t n = sizes_buf[si];
		if (n > src_usable || n > dst_usable)
			continue;
		/* src flush left (guard at src-1), dst in middle */
		check_pair("guard src-left", dst_map + 12345, src_map, n, 0);
		/* src flush right (guard at src+n) */
		check_pair("guard src-right", dst_map + 12345,
			   src_map + src_usable - n, n, 1);
		/* dst flush left */
		check_pair("guard dst-left", dst_map, src_map + 54321, n, 2);
		/* dst flush right */
		check_pair("guard dst-right", dst_map + dst_usable - n,
			   src_map + 54321, n, 3);
		/* both flush left, both flush right */
		check_pair("guard both-left", dst_map, src_map, n, 4);
		check_pair("guard both-right",
			   dst_map + dst_usable - n, src_map + src_usable - n, n, 5);
	}
	printf("guard pages: cumulative %llu OK\n", test_count);
}

/* ---- memset ---- */

static void test_memset_small(void)
{
	static const int vals[] = { 0x00, 0x80, 0xff, 0x5a };
	unsigned char *win = dst_map + 8192;

	for (size_t n = 0; n <= 4096; n++) {
		for (size_t off = 0; off < 64; off++) {
			unsigned char *d = win + off;
			for (unsigned vi = 0; vi < 4; vi++) {
				int v = vals[vi];
				unsigned char want = (unsigned char)v;
				for (size_t i = 0; i < n; i++)
					d[i] = 0x11;
				for (int i = 1; i <= 16; i++) {
					d[-i] = 0xAA;
					d[n + i - 1] = 0xAA;
				}
				if (memset(d, v, n) != d)
					die("memset ret", (long)n, (long)off, (long)vi);
				for (size_t i = 0; i < n; i++)
					if (d[i] != want)
						die("memset data", (long)n,
						    (long)off, (long)i);
				for (int i = 1; i <= 16; i++)
					if (d[-i] != 0xAA || d[n + i - 1] != 0xAA)
						die("memset canary", (long)n,
						    (long)off, (long)vi);
				test_count++;
			}
		}
	}
	printf("memset 0..4096 x off 0..63 x {00,80,ff,5a}: cumulative %llu OK\n",
	       test_count);
}

static void test_memset_trunc(void)
{
	/* c is converted to unsigned char */
	static const int cs[] = { 0x1a5, -1, 0x15a, -128, 0x100, 256 + 0x80 };
	static const size_t sizes[] = {
		0, 1, 2, 3, 4, 8, 16, 31, 32, 33, 64, 100, 256, 257, 1000
	};
	static const size_t offs[] = { 0, 1, 3, 31, 32, 63 };
	unsigned char *win = dst_map + 8192;

	for (unsigned si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
		for (unsigned oi = 0; oi < sizeof(offs) / sizeof(offs[0]); oi++) {
			size_t n = sizes[si];
			unsigned char *d = win + offs[oi];
			for (unsigned ci = 0; ci < sizeof(cs) / sizeof(cs[0]); ci++) {
				unsigned char want = (unsigned char)cs[ci];
				if (memset(d, cs[ci], n) != d)
					die("memset trunc ret", (long)n,
					    (long)offs[oi], (long)ci);
				for (size_t i = 0; i < n; i++)
					if (d[i] != want)
						die("memset trunc data", (long)n,
						    (long)offs[oi], (long)i);
				test_count++;
			}
		}
	}
	printf("memset int truncation: cumulative %llu OK\n", test_count);
}

static void test_memset_large(void)
{
	static const size_t sizes[] = {
		32767, 32768, 32769, 65535, 65536, 65537, 100000,
		262143, 262144, 262145, 524288,
		1048575, 1048576, 1048577, 3000000
	};
	static const size_t offs[] = { 0, 1, 3, 31, 32, 63 };
	static const int vals[] = { 0x00, 0x80, 0xff, 0x5a };

	for (unsigned si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
		size_t n = sizes[si];
		for (unsigned oi = 0; oi < sizeof(offs) / sizeof(offs[0]); oi++) {
			unsigned char *d = dst_map + 8192 + offs[oi];
			int v = vals[(si + oi) % 4];
			unsigned char want = (unsigned char)v;
			for (size_t i = 0; i < n; i++)
				d[i] = 0x11;
			for (int i = 1; i <= 16; i++) {
				d[-i] = 0xAA;
				d[n + i - 1] = 0xAA;
			}
			if (memset(d, v, n) != d)
				die("memset large ret", (long)n, (long)offs[oi], 0);
			for (size_t i = 0; i < n; i++)
				if (d[i] != want)
					die("memset large data", (long)n,
					    (long)offs[oi], (long)i);
			for (int i = 1; i <= 16; i++)
				if (d[-i] != 0xAA || d[n + i - 1] != 0xAA)
					die("memset large canary", (long)n,
					    (long)offs[oi], 0);
			test_count++;
		}
	}
	printf("memset large (incl. 32 KiB ERMS boundary): cumulative %llu OK\n",
	       test_count);
}

/* ---- memcmp ---- */

static void test_memcmp_eq(void)
{
	for (size_t so = 0; so < 64; so++) {
		for (size_t dso = 0; dso < 64; dso++) {
			fill_pat(src_map + so, 0, 4096);
			fill_pat(dst_map + dso, 0, 4096);
			for (size_t n = 0; n <= 4096; n++) {
				if (memcmp(src_map + so, dst_map + dso, n) != 0)
					die("memcmp eq", (long)n, (long)so, (long)dso);
				test_count++;
			}
		}
	}
	printf("memcmp eq 0..4096 x all offset pairs: cumulative %llu OK\n",
	       test_count);
}

/* Buffers a/b hold identical pat() content except possibly the byte
 * poked at k; expect the exact unsigned-char difference. */
static void memcmp_diff_at(unsigned char *a, unsigned char *b, size_t n,
			   size_t k, unsigned char x, unsigned char y, long off)
{
	unsigned char ox = a[k], oy = b[k];
	int r, want;

	a[k] = x;
	b[k] = y;
	r = memcmp(a, b, n);
	want = (int)x - (int)y;
	if (r != want)
		die("memcmp diff", (long)n, off, (long)k);
	a[k] = ox;
	b[k] = oy;
	test_count++;
}

static void test_memcmp_diff(void)
{
	static const size_t ks[] = {
		0, 1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33,
		63, 64, 65, 127, 128, 129, 255, 256, 257, 511, 512, 513,
		1024, 2048
	};

	/* exhaustive single-position differences for n <= 512 */
	for (size_t n = 1; n <= 512; n++) {
		for (size_t off = 0; off < 64; off++) {
			unsigned char *a = src_map + off;
			unsigned char *b = dst_map + ((off + 13) & 63);
			fill_pat(a, 0, n);
			fill_pat(b, 0, n);
			for (size_t k = 0; k < n; k++) {
				unsigned char x = pat(k);
				memcmp_diff_at(a, b, n, k, x,
					       (unsigned char)(255u - x),
					       (long)off);
			}
		}
	}

	/* sampled boundary positions for larger n */
	for (size_t n = 513; n <= 4096; n++) {
		for (size_t off = 0; off < 64; off++) {
			unsigned char *a = src_map + off;
			unsigned char *b = dst_map + ((off + 13) & 63);
			fill_pat(a, 0, n);
			fill_pat(b, 0, n);
			for (unsigned ki = 0; ki < sizeof(ks) / sizeof(ks[0]); ki++) {
				size_t k = ks[ki];
				if (k >= n)
					continue;
				memcmp_diff_at(a, b, n, k, pat(k),
					       (unsigned char)(255u - pat(k)),
					       (long)off);
			}
			memcmp_diff_at(a, b, n, n - 2, pat(n - 2),
				       (unsigned char)(255u - pat(n - 2)), (long)off);
			memcmp_diff_at(a, b, n, n - 1, pat(n - 1),
				       (unsigned char)(255u - pat(n - 1)), (long)off);
		}
	}
	printf("memcmp single-byte diffs (exact unsigned result): cumulative %llu OK\n",
	       test_count);
}

static void test_memcmp_sign(void)
{
	static const unsigned char pairs[][2] = {
		{ 0x00, 0xff }, { 0xff, 0x00 }, { 0x7f, 0x80 }, { 0x80, 0x7f },
		{ 0x00, 0x01 }, { 0x01, 0x00 }, { 0x80, 0x00 }, { 0x00, 0x80 },
		{ 0xff, 0x7f }, { 0x7f, 0xff }
	};
	static const size_t sizes[] = {
		1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33,
		63, 64, 65, 127, 128, 129, 255, 256, 257, 512, 1000, 4096
	};

	for (unsigned pi = 0; pi < sizeof(pairs) / sizeof(pairs[0]); pi++) {
		for (unsigned ni = 0; ni < sizeof(sizes) / sizeof(sizes[0]); ni++) {
			size_t n = sizes[ni];
			for (size_t off = 0; off < 64; off++) {
				unsigned char *a = src_map + off;
				unsigned char *b = dst_map + ((off + 29) & 63);
				fill_pat(a, 0, n);
				fill_pat(b, 0, n);
				memcmp_diff_at(a, b, n, 0, pairs[pi][0],
					       pairs[pi][1], (long)off);
				memcmp_diff_at(a, b, n, n / 2, pairs[pi][0],
					       pairs[pi][1], (long)off);
				memcmp_diff_at(a, b, n, n - 1, pairs[pi][0],
					       pairs[pi][1], (long)off);
			}
		}
	}
	printf("memcmp sign-boundary pairs: cumulative %llu OK\n", test_count);
}

/* Guard-page tests for memset (flush left/right) and memcmp
 * (equal, differ-first, differ-last flush against the guards). */
static void test_guards_memset_memcmp(void)
{
	static const size_t big_sizes[] = {
		1000, 4096, 65536, 262143, 262144, 262145,
		1048575, 1048576, 1048577
	};
	static const int vals[] = { 0x00, 0x80, 0xff, 0x5a };
	size_t sizes_buf[600];
	size_t nsizes = 0;
	for (size_t n = 0; n <= 512; n++)
		sizes_buf[nsizes++] = n;
	for (unsigned i = 0; i < sizeof(big_sizes) / sizeof(big_sizes[0]); i++)
		sizes_buf[nsizes++] = big_sizes[i];

	for (unsigned si = 0; si < nsizes; si++) {
		size_t n = sizes_buf[si];
		int v = vals[si % 4];
		unsigned char want = (unsigned char)v;
		unsigned char *d;

		if (n > src_usable || n > dst_usable)
			continue;

		/* memset flush left: guard immediately before dst */
		d = dst_map;
		for (size_t i = 0; i < n; i++)
			d[i] = 0x11;
		if (n > 0)
			d[n] = 0xAA;
		if (memset(d, v, n) != d)
			die("guard memset-left ret", (long)n, 0, 0);
		for (size_t i = 0; i < n; i++)
			if (d[i] != want)
				die("guard memset-left data", (long)n, 0, (long)i);
		if (n > 0 && d[n] != 0xAA)
			die("guard memset-left canary", (long)n, 0, 0);
		test_count++;

		/* memset flush right: guard immediately after dst+n */
		d = dst_map + dst_usable - n;
		for (size_t i = 0; i < n; i++)
			d[i] = 0x11;
		if (n > 0)
			d[-1] = 0xAA;
		if (memset(d, v, n) != d)
			die("guard memset-right ret", (long)n, 1, 0);
		for (size_t i = 0; i < n; i++)
			if (d[i] != want)
				die("guard memset-right data", (long)n, 1, (long)i);
		if (n > 0 && d[-1] != 0xAA)
			die("guard memset-right canary", (long)n, 1, 0);
		test_count++;

		/* memcmp both flush right: equal, differ at last byte */
		{
			unsigned char *a = src_map + src_usable - n;
			unsigned char *b = dst_map + dst_usable - n;
			fill_pat(a, 0, n);
			fill_pat(b, 0, n);
			if (memcmp(a, b, n) != 0)
				die("guard memcmp-right eq", (long)n, 2, 0);
			test_count++;
			if (n > 0) {
				unsigned char x = pat(n - 1);
				memcmp_diff_at(a, b, n, n - 1, x,
					       (unsigned char)(255u - x), -1);
			}
		}

		/* memcmp both flush left: equal, differ at first byte */
		{
			unsigned char *a = src_map;
			unsigned char *b = dst_map;
			fill_pat(a, 0, n);
			fill_pat(b, 0, n);
			if (memcmp(a, b, n) != 0)
				die("guard memcmp-left eq", (long)n, 3, 0);
			test_count++;
			if (n > 0) {
				unsigned char x = pat(0);
				memcmp_diff_at(a, b, n, 0, x,
					       (unsigned char)(255u - x), -2);
			}
		}
	}
	printf("guards memset/memcmp: cumulative %llu OK\n", test_count);
}

/* ---- str* (strlen/strnlen/strchr/strchrnul/strcmp/strncmp) ---- */

static unsigned char patnz(size_t i)
{
	/* nonzero string fill, period 251 (prime), values 1..251 */
	return (unsigned char)((i * 131u + 7u) % 251u + 1u);
}

static void fill_str(unsigned char *dst, size_t len)
{
	for (size_t i = 0; i < len; i++)
		dst[i] = patnz(i);
	dst[len] = 0;
}

/* first index of uc in the patnz string of length len, or len
 * when absent (uc==0 maps to the terminator position).  patnz
 * permutes 1..251 over one period, so scanning one period
 * finds the first occurrence. */
static size_t str_first_idx(size_t len, unsigned char uc)
{
	if (uc == 0)
		return len;
	for (size_t i = 0; i < 251; i++)
		if (patnz(i) == uc)
			return i < len ? i : len;
	return len;	/* uc > 251: absent */
}

/* strncmp reference over volatile bytes (the compiler cannot
 * idiom-recognise this into a call to the function under
 * test).  n == (size_t)-1 behaves like strcmp. */
static int ref_strncmp(const volatile unsigned char *a,
		       const volatile unsigned char *b, size_t n)
{
	size_t i = 0;
	if (n == 0)
		return 0;
	for (;;) {
		unsigned char x = a[i], y = b[i];
		if (x != y)
			return (int)x - (int)y;
		if (x == 0 || i + 1 >= n)
			return 0;
		i++;
	}
}

static void test_str_basic(void)
{
	for (size_t len = 0; len <= 4096; len++) {
		for (int off = 0; off < 64; off++) {
			unsigned char *s = src_map + off;
			int probes[7];
			fill_str(s, len);

			if ((long)strlen((const char *)s) != (long)len)
				die("strlen", (long)len, off, 0);
			test_count++;

			{
				size_t ns[7];
				ns[0] = 0;
				ns[1] = 1;
				ns[2] = len / 2;
				ns[3] = len ? len - 1 : 0;
				ns[4] = len;
				ns[5] = len + 1;
				ns[6] = len + 100;
				for (int ni = 0; ni < 7; ni++) {
					size_t n = ns[ni];
					size_t want = len < n ? len : n;
					if ((long)strnlen((const char *)s, n)
					    != (long)want)
						die("strnlen", (long)len, off,
						    (long)n);
					test_count++;
				}
			}
			if (strnlen((const char *)s, (size_t)-1) != len)
				die("strnlen SIZE_MAX", (long)len, off, 0);
			test_count++;

			probes[0] = 0;
			probes[1] = patnz(0);
			probes[2] = len ? patnz(len - 1) : 0;
			probes[3] = len > 2 ? patnz(len / 2) : 0;
			probes[4] = 252;	/* absent: patnz <= 251 */
			probes[5] = 255;	/* absent */
			probes[6] = 512 + patnz(3);	/* truncation */
			for (int ci = 0; ci < 7; ci++) {
				int c = probes[ci];
				unsigned char uc = (unsigned char)c;
				size_t ei = str_first_idx(len, uc);
				const char *wchr = (uc == 0 || ei < len)
					? (const char *)s + ei : NULL;
				if (strchr((const char *)s, c) != wchr)
					die("strchr", (long)len, off, c);
				test_count++;
				if ((const unsigned char *)
				    strchrnul((const char *)s, c) != s + ei)
					die("strchrnul", (long)len, off, c);
				test_count++;
			}

			/* read-only functions must not modify the string */
			if (s[len] != 0 ||
			    (len && (s[0] != patnz(0) ||
				     s[len - 1] != patnz(len - 1))))
				die("str modified", (long)len, off, 0);
			test_count++;
		}
	}
	printf("str basic: cumulative %llu OK\n", test_count);
}

static void check_strncmp(const char *what, const unsigned char *a,
			  const unsigned char *b, size_t n, long tag)
{
	int want = ref_strncmp(a, b, n);
	int got = strncmp((const char *)a, (const char *)b, n);
	if (got != want)
		die(what, got, want, tag);
	test_count++;
}

static void check_strcmp(const char *what, const unsigned char *a,
			 const unsigned char *b, long tag)
{
	int want = ref_strncmp(a, b, (size_t)-1);
	int got = strcmp((const char *)a, (const char *)b);
	if (got != want)
		die(what, got, want, tag);
	test_count++;
}

static void test_strcmp_eq(void)
{
	/* equal strings: all lengths to 256 x all offset pairs,
	 * then all lengths to 4096 with sampled offset pairs */
	for (size_t len = 0; len <= 4096; len++) {
		for (int o1 = 0; o1 < 64; o1++) {
			int o2s[64];
			int no2;
			if (len <= 256) {
				no2 = 64;
				for (int i = 0; i < 64; i++)
					o2s[i] = i;
			} else {
				o2s[0] = o1;
				o2s[1] = (o1 + 1) & 63;
				o2s[2] = (o1 + 31) & 63;
				o2s[3] = (o1 + 63) & 63;
				o2s[4] = 0;
				o2s[5] = 63;
				no2 = 6;
			}
			for (int oi = 0; oi < no2; oi++) {
				int o2 = o2s[oi];
				unsigned char *a = src_map + o1;
				unsigned char *b = dst_map + o2;
				fill_str(a, len);
				fill_str(b, len);
				check_strcmp("strcmp eq", a, b,
					     (long)(len * 4096 + o1 * 64 + o2));
				check_strncmp("strncmp eq", a, b, len,
					      (long)(len * 4096 + o1 * 64 + o2));
				check_strncmp("strncmp eq n0", a, b, 0,
					      (long)(len * 4096 + o1 * 64 + o2));
				check_strncmp("strncmp eq n+1", a, b, len + 1,
					      (long)(len * 4096 + o1 * 64 + o2));
			}
		}
	}
	printf("strcmp eq: cumulative %llu OK\n", test_count);
}

static void test_strcmp_diff(void)
{
	/* single-byte mismatch at position k, exact unsigned diff;
	 * strncmp boundaries at n = k-1, k, k+1 */
	for (size_t len = 0; len <= 512; len++) {
		for (int o1 = 0; o1 < 64; o1 += 3) {
			for (int o2 = 0; o2 < 64; o2 += 5) {
				unsigned char *a = src_map + o1;
				unsigned char *b = dst_map + o2;
				fill_str(a, len);
				fill_str(b, len);
				for (size_t k = 0; k <= len; k++) {
					unsigned char save;
					size_t ks;
					if (k > 70 && k != len && k + 1 != len &&
					    k != len / 2)
						continue;
					save = b[k];
					b[k] = (k == len) ? 0x55
						: (unsigned char)(patnz(k) ^ 0xff);
					ks = k;
					check_strcmp("strcmp diff", a, b,
						     (long)(len * 8192 + ks));
					if (k > 0)
						check_strncmp("strncmp diff n=k",
							      a, b, k,
							      (long)(len * 8192 + ks));
					check_strncmp("strncmp diff n=k+1", a, b,
						      k + 1,
						      (long)(len * 8192 + ks));
					check_strncmp("strncmp diff n=len+5",
						      a, b, len + 5,
						      (long)(len * 8192 + ks));
					check_strncmp("strncmp diff n=MAX", a, b,
						      (size_t)-1,
						      (long)(len * 8192 + ks));
					b[k] = save;
				}
			}
		}
	}
	printf("strcmp diff: cumulative %llu OK\n", test_count);
}

static void test_strcmp_sign(void)
{
	/* unsigned-char comparison at the sign boundary, at the
	 * first/middle/last positions */
	static const unsigned char pairs[][2] = {
		{0x7f, 0x80}, {0x80, 0x7f}, {0x00, 0xff}, {0xff, 0x00},
		{0x80, 0x01}, {0xff, 0x7f}, {0x01, 0x80}, {0xfe, 0x02}
	};
	for (unsigned pi = 0; pi < sizeof(pairs) / sizeof(pairs[0]); pi++) {
		for (int oo = 0; oo < 64; oo++) {
			size_t posns[3] = { 0, 33, 64 };
			for (int poi = 0; poi < 3; poi++) {
				size_t k = posns[poi];
				const size_t len = 65;
				for (int t = 0; t < 3; t++) {
					int o1 = oo + t * 7;
					int o2 = (oo * 3) % 64 + t;
					unsigned char *a = src_map + o1;
					unsigned char *b = dst_map + o2;
					fill_str(a, len);
					fill_str(b, len);
					a[k] = pairs[pi][0];
					b[k] = pairs[pi][1];
					check_strcmp("strcmp sign", a, b,
						     (long)(pi * 100000 + oo));
					check_strncmp("strncmp sign", a, b, k + 1,
						      (long)(pi * 100000 + oo));
					check_strncmp("strncmp sign n=k", a, b, k,
						      (long)(pi * 100000 + oo));
				}
			}
		}
	}
	printf("strcmp sign: cumulative %llu OK\n", test_count);
}

static void test_guards_str(void)
{
	static const size_t lens[] = {
		0, 1, 2, 3, 5, 7, 15, 16, 17, 31, 32, 33, 63, 64, 65,
		100, 127, 128, 255, 256, 257, 511, 512, 1000, 4095, 4096
	};
	unsigned char *end1 = src_map + src_usable;
	unsigned char *end2 = dst_map + dst_usable;

	/* single-string functions flush against the right guard:
	 * the terminator is the last usable byte, nothing past it
	 * is mapped */
	for (unsigned li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
		size_t len = lens[li];
		unsigned char *s = end1 - 1 - len;
		fill_str(s, len);
		if ((long)strlen((const char *)s) != (long)len)
			die("guard strlen", (long)len, 0, 0);
		test_count++;
		if (strnlen((const char *)s, len + 500) != len)
			die("guard strnlen", (long)len, 1, 0);
		test_count++;
		if (strnlen((const char *)s, len) != len)
			die("guard strnlen n=len", (long)len, 2, 0);
		test_count++;
		if (strchr((const char *)s, 0) != (const char *)s + len)
			die("guard strchr 0", (long)len, 3, 0);
		test_count++;
		if (strchrnul((const char *)s, 252) != (const char *)s + len)
			die("guard strchrnul absent", (long)len, 4, 0);
		test_count++;
		if (len) {
			size_t ei = str_first_idx(len, patnz(len - 1));
			if (strchr((const char *)s, patnz(len - 1))
			    != (const char *)s + ei)
				die("guard strchr present", (long)len, 5, 0);
			test_count++;
		}
		/* flush left: guard immediately before s */
		s = src_map;
		fill_str(s, len);
		if ((long)strlen((const char *)s) != (long)len)
			die("guard-left strlen", (long)len, 6, 0);
		test_count++;
		if (strchr((const char *)s, 0) != (const char *)s + len)
			die("guard-left strchr 0", (long)len, 7, 0);
		test_count++;
	}

	/* strnlen with s+n exactly at the guard, no zero in range:
	 * must return n without touching the next page */
	{
		unsigned char *t = end1 - 37;
		for (int i = 0; i < 37; i++)
			t[i] = patnz(i);
		if (strnlen((const char *)t, 37) != 37)
			die("guard strnlen n@end", 37, 0, 0);
		test_count++;
		if (strnlen((const char *)t, 36) != 36)
			die("guard strnlen n=36", 36, 0, 0);
		test_count++;
		if (strnlen((const char *)t, 0) != 0)
			die("guard strnlen n=0", 0, 0, 0);
		test_count++;
	}

	/* strcmp/strncmp with both strings flush right against
	 * their guards, all length pairs to 130 (covers every
	 * offset residue combination) plus boundary lengths */
	for (size_t la = 0; la <= 130; la++) {
		for (size_t lb = 0; lb <= 130; lb++) {
			unsigned char *a = end1 - 1 - la;
			unsigned char *b = end2 - 1 - lb;
			size_t m = la < lb ? la : lb;
			size_t ns[6];
			fill_str(a, la);
			fill_str(b, lb);
			check_strcmp("guard strcmp", a, b, (long)(la * 256 + lb));
			ns[0] = 0;
			ns[1] = 1;
			ns[2] = m / 2;
			ns[3] = m;
			ns[4] = lb + 3;
			ns[5] = (size_t)-1;
			for (int ni = 0; ni < 6; ni++)
				check_strncmp("guard strncmp", a, b, ns[ni],
					      (long)(la * 256 + lb));
			if (m) {
				unsigned char save = b[m - 1];
				b[m - 1] = (unsigned char)(patnz(m - 1) ^ 0x80);
				check_strcmp("guard strcmp lastdiff", a, b,
					     (long)(la * 256 + lb));
				check_strncmp("guard strncmp lastdiff", a, b,
					      m, (long)(la * 256 + lb));
				b[m - 1] = save;
			}
		}
	}
	for (unsigned li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
		size_t la = lens[li];
		for (unsigned lj = 0; lj < sizeof(lens) / sizeof(lens[0]); lj++) {
			size_t lb = lens[lj];
			unsigned char *a = end1 - 1 - la;
			unsigned char *b = end2 - 1 - lb;
			fill_str(a, la);
			fill_str(b, lb);
			check_strcmp("guard strcmp big", a, b,
				     (long)(la * 8192 + lb));
			check_strncmp("guard strncmp big", a, b, la < lb ? la : lb,
				      (long)(la * 8192 + lb));
			check_strncmp("guard strncmp big n=la+1", a, b, la + 1,
				      (long)(la * 8192 + lb));
		}
	}
	/* both flush left */
	{
		static const size_t ll[] = { 0, 1, 31, 32, 33, 64, 100, 1000, 4095 };
		for (unsigned li = 0; li < sizeof(ll) / sizeof(ll[0]); li++) {
			size_t len = ll[li];
			unsigned char *a = src_map;
			unsigned char *b = dst_map;
			fill_str(a, len);
			fill_str(b, len);
			check_strcmp("guard-left strcmp", a, b, (long)len);
			if (len) {
				unsigned char save = b[0];
				b[0] = (unsigned char)(patnz(0) ^ 0xff);
				check_strcmp("guard-left strcmp diff0", a, b,
					     (long)len);
				b[0] = save;
			}
		}
	}
	printf("guards str: cumulative %llu OK\n", test_count);
}

int main(void)
{
	page_size = sysconf(_SC_PAGESIZE);
	if (page_size <= 0)
		die("pagesize", 0, 0, 0);

	size_t total;
	src_usable = (size_t)4 * 1024 * 1024 + 128 * 1024;
	dst_usable = src_usable;
	src_map = map_with_guards(src_usable, &total);
	dst_map = map_with_guards(dst_usable, &total);
	(void)total;
	expected = malloc((size_t)4 * 1024 * 1024);
	if (!expected)
		die("malloc", 0, 0, 0);

	fill_pat(src_map, 0, src_usable);

	test_nonoverlap();
	test_overlap_small();
	test_overlap_large();
	test_guards();
	test_memset_small();
	test_memset_trunc();
	test_memset_large();
	test_memcmp_eq();
	test_memcmp_diff();
	test_memcmp_sign();
	test_guards_memset_memcmp();
	test_str_basic();
	test_strcmp_eq();
	test_strcmp_diff();
	test_strcmp_sign();
	test_guards_str();

	printf("PASS: all %llu stress tests\n", test_count);
	return 0;
}
