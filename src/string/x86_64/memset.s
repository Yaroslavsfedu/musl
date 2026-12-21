/*
 * AVX2 (x86-64-v3) memset for x86_64.
 *
 * Size tiers:
 *   0..32      tiny: scalar/SSE branchless overlapping stores of a
 *              broadcast byte pattern, no ymm (no vzeroupper cost);
 *   33..256    small: overlapping ymm stores of the byte broadcast
 *              with vpbroadcastb (33..64, 65..128, 129..256);
 *   257..32K   large: dst aligned to 32 bytes, then a 4x32B=128B
 *              loop of vmovdqa stores and an overlapping tail;
 *   >= 32 KiB  ERMS rep stosb.  The threshold was picked by
 *              measurement on the bench stand (repeated-buffer
 *              variant bench): the aligned loop beats rep stosb
 *              up to 24 KiB (~210 vs ~198 GB/s), ties at 32 KiB,
 *              then falls off a cliff past L1 capacity (48 KiB:
 *              ~140-153 vs ~194-198 GB/s) and trails rep stosb by
 *              ~5% at 64 KiB..1 MiB, with parity again at DRAM
 *              sizes.  32 KiB is the measured crossover.
 *
 * ABI: System V AMD64.  rax = dst on return on every path (set
 * once at entry; the ERMS path saves it in r9 because rep stosb
 * needs al).  vzeroupper is executed before every ret on paths
 * that touched ymm registers.  DF is cleared on the ERMS path.
 * All stores stay strictly inside [dst, dst+n).
 */
	.text
	.p2align 4
	.global memset
	.type memset,@function
memset:
	mov %rdi,%rax		/* return value, preserved on all paths */

	cmp $32,%rdx
	ja .Lgt32

	/* ---- Tiny: 0..32 bytes, no ymm ---- */
	test %rdx,%rdx
	jz .Lret
	movzbl %sil,%esi	/* esi = fill byte, zero-extended */
	cmp $16,%rdx
	jb .Ltiny_lt16
	/* 16..32: broadcast the byte into xmm0, two overlapping stores. */
	mov %esi,%r8d
	imul $0x01010101,%r8d
	vmovd %r8d,%xmm0
	vpshufd $0,%xmm0,%xmm0
	vmovdqu %xmm0,(%rdi)
	vmovdqu %xmm0,-16(%rdi,%rdx)
	ret
.Ltiny_lt16:
	cmp $8,%rdx
	jb .Ltiny_lt8
	mov %rsi,%r8
	movabs $0x0101010101010101,%r9
	imul %r9,%r8
	mov %r8,(%rdi)
	mov %r8,-8(%rdi,%rdx)
	ret
.Ltiny_lt8:
	cmp $4,%rdx
	jb .Ltiny_lt4
	mov %esi,%r8d
	imul $0x01010101,%r8d
	mov %r8d,(%rdi)
	mov %r8d,-4(%rdi,%rdx)
	ret
.Ltiny_lt4:
	cmp $3,%rdx
	jb .Ltiny_1_2
	/* n == 3: word + byte. */
	mov %esi,%r8d
	imul $0x0101,%r8d
	mov %r8w,(%rdi)
	mov %sil,2(%rdi)
	ret
.Ltiny_1_2:
	cmp $2,%rdx
	jb .Ltiny_1
	mov %esi,%r8d
	imul $0x0101,%r8d
	mov %r8w,(%rdi)
	ret
.Ltiny_1:
	mov %sil,(%rdi)
.Lret:
	ret

.Lgt32:
	cmp $32768,%rdx
	jae .Lerms

	/* ---- Small/large: broadcast the byte into ymm0 ---- */
	movzbl %sil,%esi
	vmovd %esi,%xmm0
	vpbroadcastb %xmm0,%ymm0
	cmp $64,%rdx
	ja .Lgt64
	/* 33..64: [0,32) and [n-32,n). */
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm0,-32(%rdi,%rdx)
	vzeroupper
	ret
.Lgt64:
	cmp $128,%rdx
	ja .Lgt128
	/* 65..128: [0,64) and [n-64,n). */
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm0,32(%rdi)
	vmovdqu %ymm0,-64(%rdi,%rdx)
	vmovdqu %ymm0,-32(%rdi,%rdx)
	vzeroupper
	ret
.Lgt128:
	cmp $256,%rdx
	ja .Llarge
	/* 129..256: [0,128) and [n-128,n). */
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm0,32(%rdi)
	vmovdqu %ymm0,64(%rdi)
	vmovdqu %ymm0,96(%rdi)
	vmovdqu %ymm0,-128(%rdi,%rdx)
	vmovdqu %ymm0,-96(%rdi,%rdx)
	vmovdqu %ymm0,-64(%rdi,%rdx)
	vmovdqu %ymm0,-32(%rdi,%rdx)
	vzeroupper
	ret

.Llarge:
	mov %rdx,%rcx		/* rcx = remaining */
	mov %rdi,%r8
	neg %r8
	and $31,%r8		/* r8 = head bytes to 32-align dst */
	test %r8,%r8
	jz .Lloop
	/* n > 256, so one unaligned 32-byte store at dst is in bounds
	 * and covers the whole head (the loop rewrites the rest). */
	vmovdqu %ymm0,(%rdi)
	add %r8,%rdi
	sub %r8,%rcx
.Lloop:
	cmp $128,%rcx
	jb .Ltail
	.p2align 5
.Lloop128:
	vmovdqa %ymm0,0(%rdi)
	vmovdqa %ymm0,32(%rdi)
	vmovdqa %ymm0,64(%rdi)
	vmovdqa %ymm0,96(%rdi)
	add $128,%rdi
	sub $128,%rcx
	cmp $128,%rcx
	jae .Lloop128
.Ltail:				/* rcx < 128 bytes remaining */
	cmp $64,%rcx
	jb .Ltail_lt64
	/* 64..127: [0,64) and [rcx-64,rcx). */
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm0,32(%rdi)
	vmovdqu %ymm0,-64(%rdi,%rcx)
	vmovdqu %ymm0,-32(%rdi,%rcx)
	vzeroupper
	ret
.Ltail_lt64:
	cmp $32,%rcx
	jb .Ltail_tiny
	/* 32..63 */
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm0,-32(%rdi,%rcx)
	vzeroupper
	ret
.Ltail_tiny:			/* 0..31 (ymm may be dirty from the loop) */
	test %rcx,%rcx
	jz .Ldone
	cmp $16,%rcx
	jb .Ltt_lt16
	vmovdqu %xmm0,(%rdi)
	vmovdqu %xmm0,-16(%rdi,%rcx)
	jmp .Ldone
.Ltt_lt16:
	cmp $8,%rcx
	jb .Ltt_lt8
	vmovq %xmm0,%r8
	mov %r8,(%rdi)
	mov %r8,-8(%rdi,%rcx)
	jmp .Ldone
.Ltt_lt8:
	cmp $4,%rcx
	jb .Ltt_lt4
	vmovd %xmm0,%r8d
	mov %r8d,(%rdi)
	mov %r8d,-4(%rdi,%rcx)
	jmp .Ldone
.Ltt_lt4:
	cmp $3,%rcx
	jb .Ltt_1_2
	vmovd %xmm0,%r8d
	mov %r8w,(%rdi)
	mov %sil,2(%rdi)
	jmp .Ldone
.Ltt_1_2:
	cmp $2,%rcx
	jb .Ltt_1
	vmovd %xmm0,%r8d
	mov %r8w,(%rdi)
	jmp .Ldone
.Ltt_1:
	mov %sil,(%rdi)
.Ldone:
	vzeroupper
	ret

.Lerms:
	/* >= 32 KiB: forward rep stosb (ERMS), measured >= loop. */
	mov %rdi,%r9		/* save dst */
	movzbl %sil,%eax
	mov %rdx,%rcx
	cld
	rep stosb
	mov %r9,%rax
	ret
