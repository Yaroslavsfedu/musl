/*
 * AVX2 (x86-64-v3) memcpy/memmove for x86_64.
 *
 * Single module: memcpy / __memcpy_fwd (forward copy) and the hidden
 * __memmove_bwd (backward copy for overlapping memmove with dst > src).
 * memmove.s dispatches here.
 *
 * Size tiers:
 *   0..32    tiny: branchless overlapping scalar/SSE loads+stores,
 *            loads always complete before the first store, no ymm
 *            (no vzeroupper cost).  Overlap-safe for memmove.
 *   33..256  small: overlapping ymm loads/stores; every load lands in
 *            ymm0..ymm7 before the first store, so any overlap up to
 *            256 bytes is handled without a direction branch.
 *   >256     large: dst aligned up to 32 bytes with an overlapping
 *            head copy, then a 4x32B=128B unrolled loop (vmovdqu
 *            loads, vmovdqa stores) and an overlapping tail.
 *            At >= 1 MiB a forward rep movsb (ERMS) path is used:
 *            measured >= the vector loop there, and trivially correct
 *            for any alignment/overlap.  NT stores were rejected:
 *            catastrophic below 256 KiB in the bench harness and
 *            inconsistent at 1 MiB.
 *
 * The backward path mirrors the large loop from the end of the
 * buffers: an exact-k tail copy aligns dst_end down to 32 bytes,
 * then 128B chunks are loaded fully into registers before being
 * stored, then an overlapping load-first tail handles the front.
 * All loads/stores stay strictly inside [src, src+n) / [dst, dst+n).
 *
 * ABI: System V AMD64.  rax = dst on return on every path (set once
 * at entry and never clobbered).  vzeroupper is executed before
 * every ret on paths that touched ymm registers.  DF handling:
 * the ERMS paths set DF explicitly and clear it before returning.
 */
	.text
	.p2align 4
	.global memcpy
	.global __memcpy_fwd
	.hidden __memcpy_fwd
	.type memcpy,@function
memcpy:
__memcpy_fwd:
	mov %rdi,%rax
	cmp $32,%rdx
	ja .Lgt32

	/* ---- Tiny: 0..32 bytes, no ymm ---- */
	cmp $16,%rdx
	jb .Ltiny_lt16
	/* 16..32: two overlapping xmm loads, then the stores. */
	vmovdqu (%rsi),%xmm0
	vmovdqu -16(%rsi,%rdx),%xmm1
	vmovdqu %xmm0,(%rdi)
	vmovdqu %xmm1,-16(%rdi,%rdx)
	ret
.Ltiny_lt16:
	cmp $8,%rdx
	jb .Ltiny_lt8
	mov (%rsi),%r8
	mov -8(%rsi,%rdx),%r9
	mov %r8,(%rdi)
	mov %r9,-8(%rdi,%rdx)
	ret
.Ltiny_lt8:
	cmp $4,%rdx
	jb .Ltiny_lt4
	mov (%rsi),%r8d
	mov -4(%rsi,%rdx),%r9d
	mov %r8d,(%rdi)
	mov %r9d,-4(%rdi,%rdx)
	ret
.Ltiny_lt4:
	test %rdx,%rdx
	jz 1f
	cmp $3,%rdx
	jb .Ltiny_1_2
	/* n == 3: word + byte, loads before stores. */
	mov (%rsi),%r8w
	mov 2(%rsi),%r9b
	mov %r8w,(%rdi)
	mov %r9b,2(%rdi)
	ret
.Ltiny_1_2:
	cmp $2,%rdx
	jb .Ltiny_1
	mov (%rsi),%r8w
	mov %r8w,(%rdi)
	ret
.Ltiny_1:
	mov (%rsi),%r8b
	mov %r8b,(%rdi)
1:	ret

.Lgt32:
	cmp $256,%rdx
	ja .Llarge

	/* ---- Small: 33..256 bytes, ymm, loads before stores ---- */
	cmp $64,%rdx
	ja .Lsmall_65_256
	/* 33..64 */
	vmovdqu (%rsi),%ymm0
	vmovdqu -32(%rsi,%rdx),%ymm1
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm1,-32(%rdi,%rdx)
	vzeroupper
	ret
.Lsmall_65_256:
	cmp $128,%rdx
	ja .Lsmall_129_256
	/* 65..128: [0,64) and [n-64,n), all loads first. */
	vmovdqu (%rsi),%ymm0
	vmovdqu 32(%rsi),%ymm1
	vmovdqu -64(%rsi,%rdx),%ymm2
	vmovdqu -32(%rsi,%rdx),%ymm3
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm1,32(%rdi)
	vmovdqu %ymm2,-64(%rdi,%rdx)
	vmovdqu %ymm3,-32(%rdi,%rdx)
	vzeroupper
	ret
.Lsmall_129_256:
	/* 129..256: [0,128) and [n-128,n) into ymm0..ymm7, then stores. */
	vmovdqu (%rsi),%ymm0
	vmovdqu 32(%rsi),%ymm1
	vmovdqu 64(%rsi),%ymm2
	vmovdqu 96(%rsi),%ymm3
	lea -128(%rsi,%rdx),%r8
	vmovdqu (%r8),%ymm4
	vmovdqu 32(%r8),%ymm5
	vmovdqu 64(%r8),%ymm6
	vmovdqu 96(%r8),%ymm7
	lea -128(%rdi,%rdx),%r9
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm1,32(%rdi)
	vmovdqu %ymm2,64(%rdi)
	vmovdqu %ymm3,96(%rdi)
	vmovdqu %ymm4,(%r9)
	vmovdqu %ymm5,32(%r9)
	vmovdqu %ymm6,64(%r9)
	vmovdqu %ymm7,96(%r9)
	vzeroupper
	ret

	/* ---- Large: >256 bytes ---- */
.Llarge:
	cmp $1048576,%rdx
	jb .Llarge_loop
	/* >= 1 MiB: ERMS forward rep movsb (measured >= vector loop). */
	mov %rdx,%rcx
	cld
	rep movsb
	ret
.Llarge_loop:
	mov %rdx,%rcx		/* rcx = remaining */
	mov %rdi,%r8
	neg %r8
	and $31,%r8		/* r8 = head bytes to 32-align dst */
	test %r8,%r8
	jz .Lloop
	/* Head: copy exactly r8 bytes (1..31) with loads before stores,
	 * overlapping loads anchored inside [src, src+r8). */
	cmp $16,%r8
	jb .Lhead_lt16
	vmovdqu (%rsi),%xmm0
	vmovdqu -16(%rsi,%r8),%xmm1
	vmovdqu %xmm0,(%rdi)
	vmovdqu %xmm1,-16(%rdi,%r8)
	jmp .Lhead_done
.Lhead_lt16:
	cmp $8,%r8
	jb .Lhead_lt8
	mov (%rsi),%r9
	mov -8(%rsi,%r8),%r10
	mov %r9,(%rdi)
	mov %r10,-8(%rdi,%r8)
	jmp .Lhead_done
.Lhead_lt8:
	cmp $4,%r8
	jb .Lhead_lt4
	mov (%rsi),%r9d
	mov -4(%rsi,%r8),%r10d
	mov %r9d,(%rdi)
	mov %r10d,-4(%rdi,%r8)
	jmp .Lhead_done
.Lhead_lt4:
	/* r8 = 1..3 head bytes: word+byte for 3, word for 2, byte for 1 */
	cmp $3,%r8
	jb .Lhead_1_2
	mov (%rsi),%r9w
	mov 2(%rsi),%r10b
	mov %r9w,(%rdi)
	mov %r10b,2(%rdi)
	jmp .Lhead_done
.Lhead_1_2:
	cmp $2,%r8
	jb .Lhead_1
	mov (%rsi),%r9w
	mov %r9w,(%rdi)
	jmp .Lhead_done
.Lhead_1:
	mov (%rsi),%r9b
	mov %r9b,(%rdi)
.Lhead_done:
	add %r8,%rsi
	add %r8,%rdi		/* dst now 32-byte aligned */
	sub %r8,%rcx
.Lloop:
	cmp $128,%rcx
	jb .Ltail
	.p2align 5
.Lloop128:
	vmovdqu 0(%rsi),%ymm0
	vmovdqu 32(%rsi),%ymm1
	vmovdqu 64(%rsi),%ymm2
	vmovdqu 96(%rsi),%ymm3
	vmovdqa %ymm0,0(%rdi)
	vmovdqa %ymm1,32(%rdi)
	vmovdqa %ymm2,64(%rdi)
	vmovdqa %ymm3,96(%rdi)
	add $128,%rsi
	add $128,%rdi
	sub $128,%rcx
	cmp $128,%rcx
	jae .Lloop128
.Ltail:				/* rcx < 128 bytes remaining */
	cmp $32,%rcx
	jb .Ltail_tiny
	cmp $64,%rcx
	jb .Ltail_32
	/* 64..127: [0,64) and [rcx-64,rcx), loads before stores. */
	vmovdqu (%rsi),%ymm0
	vmovdqu 32(%rsi),%ymm1
	vmovdqu -64(%rsi,%rcx),%ymm2
	vmovdqu -32(%rsi,%rcx),%ymm3
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm1,32(%rdi)
	vmovdqu %ymm2,-64(%rdi,%rcx)
	vmovdqu %ymm3,-32(%rdi,%rcx)
	vzeroupper
	ret
.Ltail_32:			/* 32..63 */
	vmovdqu (%rsi),%ymm0
	vmovdqu -32(%rsi,%rcx),%ymm1
	vmovdqu %ymm0,(%rdi)
	vmovdqu %ymm1,-32(%rdi,%rcx)
	vzeroupper
	ret
.Ltail_tiny:			/* 0..31 (ymm may be dirty from the loop) */
	test %rcx,%rcx
	jz .Ltail_done
	cmp $16,%rcx
	jb .Ltt_lt16
	vmovdqu (%rsi),%xmm0
	vmovdqu -16(%rsi,%rcx),%xmm1
	vmovdqu %xmm0,(%rdi)
	vmovdqu %xmm1,-16(%rdi,%rcx)
	jmp .Ltail_done
.Ltt_lt16:
	cmp $8,%rcx
	jb .Ltt_lt8
	mov (%rsi),%r8
	mov -8(%rsi,%rcx),%r9
	mov %r8,(%rdi)
	mov %r9,-8(%rdi,%rcx)
	jmp .Ltail_done
.Ltt_lt8:
	cmp $4,%rcx
	jb .Ltt_lt4
	mov (%rsi),%r8d
	mov -4(%rsi,%rcx),%r9d
	mov %r8d,(%rdi)
	mov %r9d,-4(%rdi,%rcx)
	jmp .Ltail_done
.Ltt_lt4:
	cmp $3,%rcx
	jb .Ltt_1_2
	mov (%rsi),%r8w
	mov 2(%rsi),%r9b
	mov %r8w,(%rdi)
	mov %r9b,2(%rdi)
	jmp .Ltail_done
.Ltt_1_2:
	cmp $2,%rcx
	jb .Ltt_1
	mov (%rsi),%r8w
	mov %r8w,(%rdi)
	jmp .Ltail_done
.Ltt_1:
	mov (%rsi),%r8b
	mov %r8b,(%rdi)
.Ltail_done:
	vzeroupper
	ret

/*
 * __memmove_bwd: backward copy for memmove with dst > src and
 * overlapping ranges, n > 256 (dispatch in memmove.s).
 * Entry contract: rax = dst (return value, set by memmove), rdi/rsi/rdx
 * are the original memmove arguments.  rax and rdx are preserved;
 * rcx is used as the remaining-byte counter (and as scratch during
 * the head copy, where rdx still holds n).
 */
	.global __memmove_bwd
	.hidden __memmove_bwd
	.type __memmove_bwd,@function
__memmove_bwd:
	cmp $1048576,%rdx
	jb .Lbwd_loop_path
	/* >= 1 MiB: backward ERMS rep movsb. */
	mov %rdx,%rcx
	lea -1(%rsi,%rdx),%rsi
	lea -1(%rdi,%rdx),%rdi
	std
	rep movsb
	cld
	ret
.Lbwd_loop_path:
	lea (%rsi,%rdx),%rsi	/* rsi = src_end */
	lea (%rdi,%rdx),%rdi	/* rdi = dst_end */
	mov %rdx,%rcx		/* rcx = remaining (reset after head) */
	mov %rdi,%r8
	and $31,%r8		/* r8 = k trailing bytes to reach alignment */
	test %r8,%r8
	jz .Lbwd_loop
	/* Copy exactly the last k bytes [rsi-k, rsi) -> [rdi-k, rdi),
	 * loads before stores.  r9/r10 = tail starts; rcx = scratch. */
	mov %rsi,%r9
	sub %r8,%r9
	mov %rdi,%r10
	sub %r8,%r10
	cmp $16,%r8
	jb .Lbhead_lt16
	vmovdqu (%r9),%xmm0
	vmovdqu -16(%r9,%r8),%xmm1
	vmovdqu %xmm0,(%r10)
	vmovdqu %xmm1,-16(%r10,%r8)
	jmp .Lbhead_done
.Lbhead_lt16:
	cmp $8,%r8
	jb .Lbhead_lt8
	mov (%r9),%rcx
	mov -8(%r9,%r8),%r11
	mov %rcx,(%r10)
	mov %r11,-8(%r10,%r8)
	jmp .Lbhead_done
.Lbhead_lt8:
	cmp $4,%r8
	jb .Lbhead_lt4
	mov (%r9),%ecx
	mov -4(%r9,%r8),%r11d
	mov %ecx,(%r10)
	mov %r11d,-4(%r10,%r8)
	jmp .Lbhead_done
.Lbhead_lt4:
	/* k = r8 = 1..3 tail bytes at [r9, r9+k) -> [r10, r10+k) */
	cmp $3,%r8
	jb .Lbhead_1_2
	mov (%r9),%cx
	mov 2(%r9),%r11b
	mov %cx,(%r10)
	mov %r11b,2(%r10)
	jmp .Lbhead_done
.Lbhead_1_2:
	cmp $2,%r8
	jb .Lbhead_1
	mov (%r9),%cx
	mov %cx,(%r10)
	jmp .Lbhead_done
.Lbhead_1:
	mov (%r9),%cl
	mov %cl,(%r10)
.Lbhead_done:
	sub %r8,%rsi
	sub %r8,%rdi		/* dst_end now 32-byte aligned */
	mov %rdx,%rcx
	sub %r8,%rcx		/* rcx = remaining */
.Lbwd_loop:
	cmp $128,%rcx
	jb .Lbwd_tail
	.p2align 5
.Lbwd_lp:
	vmovdqu -128(%rsi),%ymm0
	vmovdqu -96(%rsi),%ymm1
	vmovdqu -64(%rsi),%ymm2
	vmovdqu -32(%rsi),%ymm3
	vmovdqa %ymm0,-128(%rdi)
	vmovdqa %ymm1,-96(%rdi)
	vmovdqa %ymm2,-64(%rdi)
	vmovdqa %ymm3,-32(%rdi)
	sub $128,%rsi
	sub $128,%rdi
	sub $128,%rcx
	cmp $128,%rcx
	jae .Lbwd_lp
.Lbwd_tail:			/* rcx < 128 bytes at the front */
	cmp $64,%rcx
	jb .Lbwd_tail_lt64
	/* 64..127: loads [f, f+64) and [rsi-64, rsi) where f = rsi-rcx,
	 * all loads before stores. */
	mov %rsi,%r9
	sub %rcx,%r9
	vmovdqu (%r9),%ymm0
	vmovdqu 32(%r9),%ymm1
	vmovdqu -64(%rsi),%ymm2
	vmovdqu -32(%rsi),%ymm3
	mov %rdi,%r10
	sub %rcx,%r10
	vmovdqu %ymm0,(%r10)
	vmovdqu %ymm1,32(%r10)
	vmovdqu %ymm2,-64(%rdi)
	vmovdqu %ymm3,-32(%rdi)
	vzeroupper
	ret
.Lbwd_tail_lt64:
	cmp $32,%rcx
	jb .Lbwd_tail_tiny
	/* 32..63 */
	mov %rsi,%r9
	sub %rcx,%r9
	vmovdqu (%r9),%ymm0
	vmovdqu -32(%rsi),%ymm1
	mov %rdi,%r10
	sub %rcx,%r10
	vmovdqu %ymm0,(%r10)
	vmovdqu %ymm1,-32(%rdi)
	vzeroupper
	ret
.Lbwd_tail_tiny:		/* 0..31 at the front; rcx reusable now */
	test %rcx,%rcx
	jz .Lbwd_done
	mov %rsi,%r9
	sub %rcx,%r9
	mov %rdi,%r10
	sub %rcx,%r10
	cmp $16,%rcx
	jb .Lbt_lt16
	vmovdqu (%r9),%xmm0
	vmovdqu -16(%rsi),%xmm1
	vmovdqu %xmm0,(%r10)
	vmovdqu %xmm1,-16(%rdi)
	jmp .Lbwd_done
.Lbt_lt16:
	cmp $8,%rcx
	jb .Lbt_lt8
	mov (%r9),%rcx
	mov -8(%rsi),%r11
	mov %rcx,(%r10)
	mov %r11,-8(%rdi)
	jmp .Lbwd_done
.Lbt_lt8:
	cmp $4,%rcx
	jb .Lbt_lt8_4
	mov (%r9),%ecx
	mov -4(%rsi),%r11d
	mov %ecx,(%r10)
	mov %r11d,-4(%rdi)
	jmp .Lbwd_done
.Lbt_lt8_4:
	/* rcx = 1..3 front bytes [r9, rsi) -> [r10, rdi) */
	cmp $3,%rcx
	jb .Lbt_1_2
	mov (%r9),%cx
	mov -1(%rsi),%r11b
	mov %cx,(%r10)
	mov %r11b,-1(%rdi)
	jmp .Lbwd_done
.Lbt_1_2:
	cmp $2,%rcx
	jb .Lbt_1
	mov (%r9),%cx
	mov %cx,(%r10)
	jmp .Lbwd_done
.Lbt_1:
	mov (%r9),%cl
	mov %cl,(%r10)
.Lbwd_done:
	vzeroupper
	ret
