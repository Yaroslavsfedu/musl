/*
 * AVX2/BMI1 (x86-64-v3) strncmp for x86_64.
 *
 * Thin wrapper over the shared strcmp core in strcmp.s: the
 * core takes the remaining-bytes limit in r11 (positions in
 * the s1-aligned frame, initially (s1&31)+n) and masks event
 * lanes at or above the limit in the tail window, so no byte
 * at or beyond s1+n / s2+n can influence the result (and, by
 * the phase logic in the core, no block containing only such
 * bytes is ever loaded).  n == 0 returns 0 without touching
 * either string.  An overflowing (s1&31)+n is treated as
 * unbounded, exact in practice for the same reason as in
 * strnlen.
 *
 * ABI: System V AMD64.  vzeroupper before the n == 0 ret
 * (uniformity; no ymm state exists yet on that path).
 */
	.text
	.p2align 4
	.global strncmp
	.type strncmp,@function
strncmp:
	test %rdx,%rdx
	je .Lzero
	mov %edi,%r11d
	and $31,%r11d
	add %rdx,%r11
	jnc .Lok
	movabs $0x7fffffffffffffff,%r11
.Lok:
	jmp __strcmp_impl
.Lzero:
	xor %eax,%eax
	vzeroupper
	ret
	.size strncmp,.-strncmp
