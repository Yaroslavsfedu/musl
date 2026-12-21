/*
 * AVX2/BMI1 (x86-64-v3) memcmp for x86_64.
 *
 * C semantics: bytes are compared as unsigned char; the return
 * value is the exact difference (int)uc1 - (int)uc2 of the first
 * differing pair, or 0 when all n bytes are equal.
 *
 * Safety: never reads outside [s1, s1+n) or [s2, s2+n).  The
 * overlapping-load tricks are anchored on n (first block at
 * offset 0, last block at offset n-width), and the large loop
 * only touches whole 32-byte chunks inside the remaining range
 * plus one final overlapping block ending exactly at s+n.
 *
 * Size tiers:
 *   0        return 0;
 *   1        single unsigned byte difference;
 *   2..3     one 16-bit load pair (rol $16 turns little-endian
 *            order into lexicographic order), byte 2 separately;
 *   4..7     32-bit load pairs + bswap (big-endian order gives
 *            lexicographic unsigned compare in one cmp);
 *   8..15    64-bit load pairs + bswap, same trick;
 *   16..32   two xmm blocks, pcmpeqb + pmovmskb + tzcnt locate;
 *   >32      one unaligned 32-byte head block (safe: n > 32)
 *            aligns s1 to 32 bytes, then 4x32B=128B chunks
 *            (vmovdqa on s1, vmovdqu on s2) located with
 *            vpmovmskb + tzcnt (BMI1), 32-byte chunks, and a
 *            final overlapping [end-32, end) block.
 *
 * Mismatches in the bswap tiers are located by a scalar scan
 * that is guaranteed to find the differing byte inside [0, n).
 *
 * ABI: System V AMD64.  vzeroupper is executed before every ret
 * on paths that touched ymm registers.
 */
	.text
	.p2align 4
	.global memcmp
	.type memcmp,@function
memcmp:
	cmp $32,%rdx
	ja .Lgt32

	/* ---- Tiny: 0..32 bytes, no ymm ---- */
	cmp $16,%rdx
	jb .Llt16
	/* 16..32: [0,16) and [n-16,n) xmm blocks. */
	vmovdqu (%rdi),%xmm0
	vmovdqu (%rsi),%xmm1
	vpcmpeqb %xmm1,%xmm0,%xmm0
	vpmovmskb %xmm0,%r8d
	vmovdqu -16(%rdi,%rdx),%xmm0
	vmovdqu -16(%rsi,%rdx),%xmm1
	vpcmpeqb %xmm1,%xmm0,%xmm0
	vpmovmskb %xmm0,%r9d
	cmp $0xffff,%r8d
	jne .Lmm_first16
	cmp $0xffff,%r9d
	je .Leq0
	not %r9d
	tzcnt %r9d,%r9d
	lea -16(%rdx,%r9),%rax	/* rax = index of first difference */
	movzbl (%rdi,%rax),%r8d
	movzbl (%rsi,%rax),%r9d
	sub %r9d,%r8d
	mov %r8d,%eax
	ret
.Lmm_first16:
	not %r8d
	tzcnt %r8d,%r8d
	movzbl (%rdi,%r8),%r9d
	movzbl (%rsi,%r8),%r10d
	sub %r10d,%r9d
	mov %r9d,%eax
	ret

.Llt16:
	cmp $8,%rdx
	jb .Llt8
	/* 8..15: 64-bit pairs, bswap to big-endian for one cmp. */
	mov (%rdi),%rax
	mov -8(%rdi,%rdx),%r8
	mov (%rsi),%rcx
	mov -8(%rsi,%rdx),%r9
	bswap %rax
	bswap %rcx
	bswap %r8
	bswap %r9
	cmp %rcx,%rax
	jne .Lfind
	cmp %r9,%r8
	jne .Lfind
	jmp .Leq0

.Llt8:
	cmp $4,%rdx
	jb .Llt4
	/* 4..7: 32-bit pairs, bswap to big-endian for one cmp. */
	mov (%rdi),%eax
	mov -4(%rdi,%rdx),%r8d
	mov (%rsi),%ecx
	mov -4(%rsi,%rdx),%r9d
	bswap %eax
	bswap %ecx
	bswap %r8d
	bswap %r9d
	cmp %ecx,%eax
	jne .Lfind
	cmp %r9d,%r8d
	jne .Lfind
	jmp .Leq0

.Llt4:
	test %rdx,%rdx
	jz .Leq0
	cmp $2,%rdx
	jb .Lone
	/* 2..3: 16-bit pair; rol $16 puts byte0 in the top byte. */
	movzwl (%rdi),%eax
	movzwl (%rsi),%ecx
	rol $16,%eax
	rol $16,%ecx
	cmp %ecx,%eax
	jne .Lfind
	cmp $3,%rdx
	jb .Leq0			/* n == 2 and equal */
	movzbl 2(%rdi),%eax
	movzbl 2(%rsi),%ecx
	sub %ecx,%eax
	ret
.Lone:
	movzbl (%rdi),%eax
	movzbl (%rsi),%ecx
	sub %ecx,%eax
	ret

	/* Scalar locate of the first difference; callers guarantee
	 * one exists inside [0, n). */
.Lfind:
	xor %ecx,%ecx
.Lfind_loop:
	movzbl (%rdi,%rcx),%r8d
	movzbl (%rsi,%rcx),%r9d
	cmp %r9d,%r8d
	jne .Lfind_diff
	inc %rcx
	jmp .Lfind_loop
.Lfind_diff:
	mov %r8d,%eax
	sub %r9d,%eax
	ret

.Leq0:
	xor %eax,%eax
	ret

	/* ---- Large: > 32 bytes ---- */
.Lgt32:
	mov %rdi,%r8
	neg %r8
	and $31,%r8		/* r8 = bytes to align s1 up to 32 */
	test %r8,%r8
	jz .Lloop_top
	/* n > 32, so one unaligned 32-byte block at offset 0 is in
	 * bounds; it also covers every byte before the aligned
	 * pointer below. */
	vmovdqu (%rdi),%ymm0
	vmovdqu (%rsi),%ymm1
	vpcmpeqb %ymm1,%ymm0,%ymm0
	vpmovmskb %ymm0,%eax
	cmp $-1,%eax
	je .Lhead_ok
	not %eax
	tzcnt %eax,%eax
	movzbl (%rdi,%rax),%r8d
	movzbl (%rsi,%rax),%r9d
	sub %r9d,%r8d
	mov %r8d,%eax
	vzeroupper
	ret
.Lhead_ok:
	add %r8,%rdi
	add %r8,%rsi
	sub %r8,%rdx		/* rdx = remaining; rdi now 32-aligned */
.Lloop_top:
	cmp $128,%rdx
	jb .Ltail32
	.p2align 5
.Lloop128:
	vmovdqa 0(%rdi),%ymm0
	vmovdqu 0(%rsi),%ymm1
	vpcmpeqb %ymm1,%ymm0,%ymm0
	vpmovmskb %ymm0,%eax
	cmp $-1,%eax
	jne .Lmm0
	vmovdqa 32(%rdi),%ymm0
	vmovdqu 32(%rsi),%ymm1
	vpcmpeqb %ymm1,%ymm0,%ymm0
	vpmovmskb %ymm0,%eax
	cmp $-1,%eax
	jne .Lmm32
	vmovdqa 64(%rdi),%ymm0
	vmovdqu 64(%rsi),%ymm1
	vpcmpeqb %ymm1,%ymm0,%ymm0
	vpmovmskb %ymm0,%eax
	cmp $-1,%eax
	jne .Lmm64
	vmovdqa 96(%rdi),%ymm0
	vmovdqu 96(%rsi),%ymm1
	vpcmpeqb %ymm1,%ymm0,%ymm0
	vpmovmskb %ymm0,%eax
	cmp $-1,%eax
	jne .Lmm96
	add $128,%rdi
	add $128,%rsi
	sub $128,%rdx
	cmp $128,%rdx
	jae .Lloop128
.Ltail32:
	cmp $32,%rdx
	jb .Ltail_overlap
	.p2align 4
.Lchunk32:
	vmovdqa (%rdi),%ymm0
	vmovdqu (%rsi),%ymm1
	vpcmpeqb %ymm1,%ymm0,%ymm0
	vpmovmskb %ymm0,%eax
	cmp $-1,%eax
	jne .Lmm0
	add $32,%rdi
	add $32,%rsi
	sub $32,%rdx
	cmp $32,%rdx
	jae .Lchunk32
.Ltail_overlap:
	/* rdx < 32 bytes unverified at the end; compare the final
	 * block [end-32, end) of both buffers (n > 32 keeps both
	 * loads in bounds).  The already-verified overlap is equal,
	 * so tzcnt locates the first unverified difference. */
	lea (%rdi,%rdx),%r8	/* s1_end */
	lea (%rsi,%rdx),%r9	/* s2_end */
	vmovdqu -32(%r8),%ymm0
	vmovdqu -32(%r9),%ymm1
	vpcmpeqb %ymm1,%ymm0,%ymm0
	vpmovmskb %ymm0,%eax
	cmp $-1,%eax
	je .Leq0_ymm
	not %eax
	tzcnt %eax,%eax
	movzbl -32(%r8,%rax),%r8d
	movzbl -32(%r9,%rax),%r9d
	sub %r9d,%r8d
	mov %r8d,%eax
	vzeroupper
	ret
.Leq0_ymm:
	vzeroupper
	xor %eax,%eax
	ret

	/* eax = equality mask of the mismatching chunk, rcx = its
	 * offset from the current pointers (rdi/rsi). */
.Lmm0:
	xor %ecx,%ecx
	jmp .Lmm_common
.Lmm32:
	mov $32,%ecx
	jmp .Lmm_common
.Lmm64:
	mov $64,%ecx
	jmp .Lmm_common
.Lmm96:
	mov $96,%ecx
.Lmm_common:
	not %eax
	tzcnt %eax,%eax
	add %rcx,%rax
	movzbl (%rdi,%rax),%r8d
	movzbl (%rsi,%rax),%r9d
	sub %r9d,%r8d
	mov %r8d,%eax
	vzeroupper
	ret
