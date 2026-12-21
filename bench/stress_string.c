/*
 * stress_string.c - hard correctness stress test for memcpy/memmove.
 *
 * Link against the musl build under test, e.g.:
 *   <prefix>/bin/musl-gcc -O2 -static -o stress_string bench/stress_string.c
 * (plain host gcc also works, e.g. to test a standalone asm object
 * with renamed symbols).
 *
 * Coverage:
 *  - memcpy/memmove, sizes 0..4096, src/dst offsets 0..63 (all pairs),
 *    return value == dst, content + canary checks;
 *  - large sizes around the 256 KiB / 1 MiB boundaries;
 *  - memmove overlap: dst-src delta -128..+128 for all sizes 0..4096,
 *    plus large overlapping copies (incl. > 1 MiB backward path);
 *  - guard pages: buffers flush against PROT_NONE pages on the left
 *    and on the right - any out-of-range read/write segfaults.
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

	printf("PASS: all %llu stress tests\n", test_count);
	return 0;
}
