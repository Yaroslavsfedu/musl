/*
 * AVX2/BMI1 (x86-64-v3) strcmp core for x86_64 (also used by
 * strncmp via a finite limit register; see strncmp.s).
 *
 * Windows are anchored to s1's 32-byte aligned blocks: window
 * k covers string positions [32k-o1, 32k-o1+32), o1 = s1&31.
 * s2's bytes for the same window are produced by a funnel
 * shift (vperm2i128 + three vpshufb ORed together) of s2
 * blocks, because o2 = s2&31 may differ from o1.  Events in a
 * window are (byte differs) | (s1 byte is 0) | (s2 byte is
 * 0); at the first event lane the actual bytes are compared
 * scalar-wise, which yields 0 when both are zero and the
 * exact unsigned-char difference otherwise.
 *
 * Page safety with o1 != o2 (the hard part): the block of s2
 * that follows the currently loaded one must NOT be loaded
 * speculatively, it could sit in the next (unmapped) page
 * when s2 terminates inside the current window.  Each window
 * is therefore processed in two phases.  Phase 1 compares
 * only the prefix covered by already-loaded blocks (the
 * not-yet-loaded block is replaced by a zero vector in the
 * funnel and the affected lanes are masked out of the event
 * mask).  Only when the phase-1 prefix is proven equal and
 * zero-free in both strings is the frontier known to have
 * reached the first byte of the next s2 block, and only then
 * is that block loaded (phase 2) and the rest of the window
 * compared in full.  The s1 next block is loaded at window
 * advance, when the whole previous window is known clean, so
 * its first byte position is exactly the proven frontier.
 * All loads are 32-byte aligned, hence confined to one page.
 * The direction of the s2 lookahead depends on the sign of
 * delta = o2-o1, hence the two loop bodies; event resolution
 * (and therefore the return value) is shared.
 *
 * strncmp limits: r11 counts the remaining positions of the
 * current window frame (initially o1+n); lanes at or above
 * the limit are masked out of events in the tail window, and
 * a clean phase 1 that already covers the limit returns 0
 * without loading anything further.  strcmp enters with a
 * huge limit, so it never takes the bounded paths.
 *
 * Masks (valid lanes, phase-1 prefix, tail end) are built
 * with vpcmpgtb against a [0..31] ramp constant, as AVX2 has
 * no register-count vpslldq.
 *
 * ABI: System V AMD64.  __strcmp_impl is hidden and reached
 * by jmp from strcmp/strncmp only; it preserves r12 via
 * push/pop.  vzeroupper before every ret.
 */
	.text
	.p2align 4
	.global strcmp
	.type strcmp,@function
strcmp:
	movabs $0x7fffffffffffffff,%r11
	jmp __strcmp_impl
	.size strcmp,.-strcmp

	.p2align 4
	.global __strcmp_impl
	.hidden __strcmp_impl
	.type __strcmp_impl,@function
__strcmp_impl:
	push %r12
	mov %rdi,%rax
	and $-32,%rax
	mov %edi,%r8d
	and $31,%r8d
	mov %esi,%r9d
	and $31,%r9d
	mov %r9,%r10
	sub %r8,%r10
	and $-32,%rsi
	vpxor %ymm13,%ymm13,%ymm13
	vpcmpeqb %ymm15,%ymm15,%ymm15
	vmovdqu .Lramp(%rip),%ymm14
	mov %r8d,%ecx
	vpbroadcastb %ecx,%ymm10
	vpcmpgtb %ymm14,%ymm10,%ymm10
	vpxor %ymm15,%ymm10,%ymm10
	test %r10,%r10
	js .Lneg
	je .Ldzero
	mov $32,%r9d
	sub %r10d,%r9d
	mov %r9d,%ecx
	vpbroadcastb %ecx,%ymm11
	vpcmpgtb %ymm14,%ymm11,%ymm11
	jmp .Lidx
.Lneg:
	mov %r10d,%r9d
	neg %r9d
	mov %r9d,%ecx
	vpbroadcastb %ecx,%ymm11
	vpcmpgtb %ymm14,%ymm11,%ymm11
	jmp .Lidx
.Ldzero:
	mov $32,%r9d
	vmovdqa %ymm15,%ymm11
	xor %ecx,%ecx
	jmp .Lidxset
.Lidx:
	mov %r9d,%ecx
.Lidxset:
	lea (%rcx,%rcx,2),%rcx
	shl $2,%rcx
	mov %rcx,%r12
	lea .Lfuntab(%rip),%r8
	vmovdqu (%r8,%r12,8),%ymm12
	vmovdqu 32(%r8,%r12,8),%ymm0
	test %r10,%r10
	js .LbodyB
	vmovdqa (%rax),%ymm1
	vmovdqa (%rsi),%ymm2
	.p2align 4
.LAtop:
	test %r11,%r11
	je .Lret0
	cmp $32,%r11
	jb .Latail
	vpand %ymm10,%ymm11,%ymm14
	jmp .Laph1
.Latail:
	vmovdqu .Lramp(%rip),%ymm8
	mov %r11d,%ecx
	vpbroadcastb %ecx,%ymm9
	vpcmpgtb %ymm8,%ymm9,%ymm9
	vpand %ymm10,%ymm11,%ymm14
	vpand %ymm9,%ymm14,%ymm14
.Laph1:
	test %r10,%r10
	jne .Laph1f
	vmovdqa %ymm2,%ymm4
	jmp .Laev1
.Laph1f:
	vperm2i128 $0x21,%ymm13,%ymm2,%ymm8
	vpshufb %ymm12,%ymm8,%ymm9
	vpshufb %ymm0,%ymm13,%ymm4
	vmovdqu 64(%r8,%r12,8),%ymm5
	vpshufb %ymm5,%ymm2,%ymm5
	vpor %ymm4,%ymm9,%ymm4
	vpor %ymm5,%ymm4,%ymm4
.Laev1:
	vpcmpeqb %ymm4,%ymm1,%ymm5
	vpxor %ymm15,%ymm5,%ymm5
	vpcmpeqb %ymm1,%ymm13,%ymm6
	vpcmpeqb %ymm4,%ymm13,%ymm7
	vpor %ymm6,%ymm5,%ymm5
	vpor %ymm7,%ymm5,%ymm5
	vpand %ymm14,%ymm5,%ymm5
	vpmovmskb %ymm5,%edx
	test %edx,%edx
	jne .LresEv
	cmp $32,%r11
	jb .Latc
	jmp .Laph2
.Latc:
	cmp %r9,%r11
	jbe .Lret0
.Laph2:
	test %r10,%r10
	je .LadvA
	vmovdqa 32(%rsi),%ymm3
	cmp $32,%r11
	jb .Lat2
	vmovdqa %ymm10,%ymm14
	jmp .Laf2
.Lat2:
	vmovdqu .Lramp(%rip),%ymm8
	mov %r11d,%ecx
	vpbroadcastb %ecx,%ymm9
	vpcmpgtb %ymm8,%ymm9,%ymm9
	vpand %ymm9,%ymm10,%ymm14
.Laf2:
	vperm2i128 $0x21,%ymm3,%ymm2,%ymm8
	vpshufb %ymm12,%ymm8,%ymm9
	vpshufb %ymm0,%ymm3,%ymm4
	vmovdqu 64(%r8,%r12,8),%ymm5
	vpshufb %ymm5,%ymm2,%ymm5
	vpor %ymm4,%ymm9,%ymm4
	vpor %ymm5,%ymm4,%ymm4
	vpcmpeqb %ymm4,%ymm1,%ymm5
	vpxor %ymm15,%ymm5,%ymm5
	vpcmpeqb %ymm1,%ymm13,%ymm6
	vpcmpeqb %ymm4,%ymm13,%ymm7
	vpor %ymm6,%ymm5,%ymm5
	vpor %ymm7,%ymm5,%ymm5
	vpand %ymm14,%ymm5,%ymm5
	vpmovmskb %ymm5,%edx
	test %edx,%edx
	jne .LresEv
.LadvA:
	cmp $32,%r11
	jb .Lret0
	vmovdqa %ymm15,%ymm10
	add $32,%rax
	add $32,%rsi
	sub $32,%r11
	vmovdqa (%rax),%ymm1
	test %r10,%r10
	jne .LrotA
	vmovdqa (%rsi),%ymm2
	jmp .LAtop
.LrotA:
	vmovdqa %ymm3,%ymm2
	jmp .LAtop
	.p2align 4
.LbodyB:
	vmovdqa (%rax),%ymm1
	vpxor %ymm3,%ymm3,%ymm3
.LBtop:
	test %r11,%r11
	je .Lret0
	cmp $32,%r11
	jb .Lbtail
	vpand %ymm10,%ymm11,%ymm14
	jmp .Lbp1
.Lbtail:
	vmovdqu .Lramp(%rip),%ymm8
	mov %r11d,%ecx
	vpbroadcastb %ecx,%ymm9
	vpcmpgtb %ymm8,%ymm9,%ymm9
	vpand %ymm10,%ymm11,%ymm14
	vpand %ymm9,%ymm14,%ymm14
.Lbp1:
	vperm2i128 $0x21,%ymm13,%ymm3,%ymm8
	vpshufb %ymm12,%ymm8,%ymm9
	vpshufb %ymm0,%ymm13,%ymm4
	vmovdqu 64(%r8,%r12,8),%ymm5
	vpshufb %ymm5,%ymm3,%ymm5
	vpor %ymm4,%ymm9,%ymm4
	vpor %ymm5,%ymm4,%ymm4
	vpcmpeqb %ymm4,%ymm1,%ymm5
	vpxor %ymm15,%ymm5,%ymm5
	vpcmpeqb %ymm1,%ymm13,%ymm6
	vpcmpeqb %ymm4,%ymm13,%ymm7
	vpor %ymm6,%ymm5,%ymm5
	vpor %ymm7,%ymm5,%ymm5
	vpand %ymm14,%ymm5,%ymm5
	vpmovmskb %ymm5,%edx
	test %edx,%edx
	jne .LresEv
	cmp $32,%r11
	jb .Lbtc
	jmp .Lbload
.Lbtc:
	cmp %r9,%r11
	jbe .Lret0
.Lbload:
	vmovdqa (%rsi),%ymm2
	cmp $32,%r11
	jb .Lbt2
	vmovdqa %ymm10,%ymm14
	jmp .Lbf2
.Lbt2:
	vmovdqu .Lramp(%rip),%ymm8
	mov %r11d,%ecx
	vpbroadcastb %ecx,%ymm9
	vpcmpgtb %ymm8,%ymm9,%ymm9
	vpand %ymm9,%ymm10,%ymm14
.Lbf2:
	vperm2i128 $0x21,%ymm2,%ymm3,%ymm8
	vpshufb %ymm12,%ymm8,%ymm9
	vpshufb %ymm0,%ymm2,%ymm4
	vmovdqu 64(%r8,%r12,8),%ymm5
	vpshufb %ymm5,%ymm3,%ymm5
	vpor %ymm4,%ymm9,%ymm4
	vpor %ymm5,%ymm4,%ymm4
	vpcmpeqb %ymm4,%ymm1,%ymm5
	vpxor %ymm15,%ymm5,%ymm5
	vpcmpeqb %ymm1,%ymm13,%ymm6
	vpcmpeqb %ymm4,%ymm13,%ymm7
	vpor %ymm6,%ymm5,%ymm5
	vpor %ymm7,%ymm5,%ymm5
	vpand %ymm14,%ymm5,%ymm5
	vpmovmskb %ymm5,%edx
	test %edx,%edx
	jne .LresEv
.LadvB:
	cmp $32,%r11
	jb .Lret0
	vmovdqa %ymm15,%ymm10
	vmovdqa %ymm2,%ymm3
	add $32,%rax
	add $32,%rsi
	sub $32,%r11
	vmovdqa (%rax),%ymm1
	jmp .LBtop
.LresEv:
	tzcnt %edx,%edx
	lea (%rsi,%r10,1),%r9
	movzbl (%rax,%rdx,1),%eax
	movzbl (%r9,%rdx,1),%ecx
	sub %ecx,%eax
	pop %r12
	vzeroupper
	ret
.Lret0:
	xor %eax,%eax
	pop %r12
	vzeroupper
	ret
	.size __strcmp_impl,.-__strcmp_impl

	.section .rodata
	.p2align 5
.Lramp:
	.byte 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
	.byte 16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
	.p2align 5
.Lfuntab:
	/* funnel shift 0: IdxA, IdxB, IdxC */
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	.byte 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 1: IdxA, IdxB, IdxC */
	.byte 15,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,15,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	.byte 255,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,255,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 2: IdxA, IdxB, IdxC */
	.byte 14,15,128,128,128,128,128,128,128,128,128,128,128,128,128,128,14,15,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	.byte 254,255,0,1,2,3,4,5,6,7,8,9,10,11,12,13,254,255,0,1,2,3,4,5,6,7,8,9,10,11,12,13
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 3: IdxA, IdxB, IdxC */
	.byte 13,14,15,128,128,128,128,128,128,128,128,128,128,128,128,128,13,14,15,128,128,128,128,128,128,128,128,128,128,128,128,128
	.byte 253,254,255,0,1,2,3,4,5,6,7,8,9,10,11,12,253,254,255,0,1,2,3,4,5,6,7,8,9,10,11,12
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 4: IdxA, IdxB, IdxC */
	.byte 12,13,14,15,128,128,128,128,128,128,128,128,128,128,128,128,12,13,14,15,128,128,128,128,128,128,128,128,128,128,128,128
	.byte 252,253,254,255,0,1,2,3,4,5,6,7,8,9,10,11,252,253,254,255,0,1,2,3,4,5,6,7,8,9,10,11
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 5: IdxA, IdxB, IdxC */
	.byte 11,12,13,14,15,128,128,128,128,128,128,128,128,128,128,128,11,12,13,14,15,128,128,128,128,128,128,128,128,128,128,128
	.byte 251,252,253,254,255,0,1,2,3,4,5,6,7,8,9,10,251,252,253,254,255,0,1,2,3,4,5,6,7,8,9,10
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 6: IdxA, IdxB, IdxC */
	.byte 10,11,12,13,14,15,128,128,128,128,128,128,128,128,128,128,10,11,12,13,14,15,128,128,128,128,128,128,128,128,128,128
	.byte 250,251,252,253,254,255,0,1,2,3,4,5,6,7,8,9,250,251,252,253,254,255,0,1,2,3,4,5,6,7,8,9
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 7: IdxA, IdxB, IdxC */
	.byte 9,10,11,12,13,14,15,128,128,128,128,128,128,128,128,128,9,10,11,12,13,14,15,128,128,128,128,128,128,128,128,128
	.byte 249,250,251,252,253,254,255,0,1,2,3,4,5,6,7,8,249,250,251,252,253,254,255,0,1,2,3,4,5,6,7,8
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 8: IdxA, IdxB, IdxC */
	.byte 8,9,10,11,12,13,14,15,128,128,128,128,128,128,128,128,8,9,10,11,12,13,14,15,128,128,128,128,128,128,128,128
	.byte 248,249,250,251,252,253,254,255,0,1,2,3,4,5,6,7,248,249,250,251,252,253,254,255,0,1,2,3,4,5,6,7
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 9: IdxA, IdxB, IdxC */
	.byte 7,8,9,10,11,12,13,14,15,128,128,128,128,128,128,128,7,8,9,10,11,12,13,14,15,128,128,128,128,128,128,128
	.byte 247,248,249,250,251,252,253,254,255,0,1,2,3,4,5,6,247,248,249,250,251,252,253,254,255,0,1,2,3,4,5,6
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 10: IdxA, IdxB, IdxC */
	.byte 6,7,8,9,10,11,12,13,14,15,128,128,128,128,128,128,6,7,8,9,10,11,12,13,14,15,128,128,128,128,128,128
	.byte 246,247,248,249,250,251,252,253,254,255,0,1,2,3,4,5,246,247,248,249,250,251,252,253,254,255,0,1,2,3,4,5
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 11: IdxA, IdxB, IdxC */
	.byte 5,6,7,8,9,10,11,12,13,14,15,128,128,128,128,128,5,6,7,8,9,10,11,12,13,14,15,128,128,128,128,128
	.byte 245,246,247,248,249,250,251,252,253,254,255,0,1,2,3,4,245,246,247,248,249,250,251,252,253,254,255,0,1,2,3,4
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 12: IdxA, IdxB, IdxC */
	.byte 4,5,6,7,8,9,10,11,12,13,14,15,128,128,128,128,4,5,6,7,8,9,10,11,12,13,14,15,128,128,128,128
	.byte 244,245,246,247,248,249,250,251,252,253,254,255,0,1,2,3,244,245,246,247,248,249,250,251,252,253,254,255,0,1,2,3
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 13: IdxA, IdxB, IdxC */
	.byte 3,4,5,6,7,8,9,10,11,12,13,14,15,128,128,128,3,4,5,6,7,8,9,10,11,12,13,14,15,128,128,128
	.byte 243,244,245,246,247,248,249,250,251,252,253,254,255,0,1,2,243,244,245,246,247,248,249,250,251,252,253,254,255,0,1,2
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 14: IdxA, IdxB, IdxC */
	.byte 2,3,4,5,6,7,8,9,10,11,12,13,14,15,128,128,2,3,4,5,6,7,8,9,10,11,12,13,14,15,128,128
	.byte 242,243,244,245,246,247,248,249,250,251,252,253,254,255,0,1,242,243,244,245,246,247,248,249,250,251,252,253,254,255,0,1
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 15: IdxA, IdxB, IdxC */
	.byte 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,128,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,128
	.byte 241,242,243,244,245,246,247,248,249,250,251,252,253,254,255,0,241,242,243,244,245,246,247,248,249,250,251,252,253,254,255,0
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 16: IdxA, IdxB, IdxC */
	.byte 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
	.byte 240,241,242,243,244,245,246,247,248,249,250,251,252,253,254,255,240,241,242,243,244,245,246,247,248,249,250,251,252,253,254,255
	.byte 128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 17: IdxA, IdxB, IdxC */
	.byte 255,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,255,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14
	.byte 239,240,241,242,243,244,245,246,247,248,249,250,251,252,253,254,239,240,241,242,243,244,245,246,247,248,249,250,251,252,253,254
	.byte 15,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128,15,128,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 18: IdxA, IdxB, IdxC */
	.byte 254,255,0,1,2,3,4,5,6,7,8,9,10,11,12,13,254,255,0,1,2,3,4,5,6,7,8,9,10,11,12,13
	.byte 238,239,240,241,242,243,244,245,246,247,248,249,250,251,252,253,238,239,240,241,242,243,244,245,246,247,248,249,250,251,252,253
	.byte 14,15,128,128,128,128,128,128,128,128,128,128,128,128,128,128,14,15,128,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 19: IdxA, IdxB, IdxC */
	.byte 253,254,255,0,1,2,3,4,5,6,7,8,9,10,11,12,253,254,255,0,1,2,3,4,5,6,7,8,9,10,11,12
	.byte 237,238,239,240,241,242,243,244,245,246,247,248,249,250,251,252,237,238,239,240,241,242,243,244,245,246,247,248,249,250,251,252
	.byte 13,14,15,128,128,128,128,128,128,128,128,128,128,128,128,128,13,14,15,128,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 20: IdxA, IdxB, IdxC */
	.byte 252,253,254,255,0,1,2,3,4,5,6,7,8,9,10,11,252,253,254,255,0,1,2,3,4,5,6,7,8,9,10,11
	.byte 236,237,238,239,240,241,242,243,244,245,246,247,248,249,250,251,236,237,238,239,240,241,242,243,244,245,246,247,248,249,250,251
	.byte 12,13,14,15,128,128,128,128,128,128,128,128,128,128,128,128,12,13,14,15,128,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 21: IdxA, IdxB, IdxC */
	.byte 251,252,253,254,255,0,1,2,3,4,5,6,7,8,9,10,251,252,253,254,255,0,1,2,3,4,5,6,7,8,9,10
	.byte 235,236,237,238,239,240,241,242,243,244,245,246,247,248,249,250,235,236,237,238,239,240,241,242,243,244,245,246,247,248,249,250
	.byte 11,12,13,14,15,128,128,128,128,128,128,128,128,128,128,128,11,12,13,14,15,128,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 22: IdxA, IdxB, IdxC */
	.byte 250,251,252,253,254,255,0,1,2,3,4,5,6,7,8,9,250,251,252,253,254,255,0,1,2,3,4,5,6,7,8,9
	.byte 234,235,236,237,238,239,240,241,242,243,244,245,246,247,248,249,234,235,236,237,238,239,240,241,242,243,244,245,246,247,248,249
	.byte 10,11,12,13,14,15,128,128,128,128,128,128,128,128,128,128,10,11,12,13,14,15,128,128,128,128,128,128,128,128,128,128
	/* funnel shift 23: IdxA, IdxB, IdxC */
	.byte 249,250,251,252,253,254,255,0,1,2,3,4,5,6,7,8,249,250,251,252,253,254,255,0,1,2,3,4,5,6,7,8
	.byte 233,234,235,236,237,238,239,240,241,242,243,244,245,246,247,248,233,234,235,236,237,238,239,240,241,242,243,244,245,246,247,248
	.byte 9,10,11,12,13,14,15,128,128,128,128,128,128,128,128,128,9,10,11,12,13,14,15,128,128,128,128,128,128,128,128,128
	/* funnel shift 24: IdxA, IdxB, IdxC */
	.byte 248,249,250,251,252,253,254,255,0,1,2,3,4,5,6,7,248,249,250,251,252,253,254,255,0,1,2,3,4,5,6,7
	.byte 232,233,234,235,236,237,238,239,240,241,242,243,244,245,246,247,232,233,234,235,236,237,238,239,240,241,242,243,244,245,246,247
	.byte 8,9,10,11,12,13,14,15,128,128,128,128,128,128,128,128,8,9,10,11,12,13,14,15,128,128,128,128,128,128,128,128
	/* funnel shift 25: IdxA, IdxB, IdxC */
	.byte 247,248,249,250,251,252,253,254,255,0,1,2,3,4,5,6,247,248,249,250,251,252,253,254,255,0,1,2,3,4,5,6
	.byte 231,232,233,234,235,236,237,238,239,240,241,242,243,244,245,246,231,232,233,234,235,236,237,238,239,240,241,242,243,244,245,246
	.byte 7,8,9,10,11,12,13,14,15,128,128,128,128,128,128,128,7,8,9,10,11,12,13,14,15,128,128,128,128,128,128,128
	/* funnel shift 26: IdxA, IdxB, IdxC */
	.byte 246,247,248,249,250,251,252,253,254,255,0,1,2,3,4,5,246,247,248,249,250,251,252,253,254,255,0,1,2,3,4,5
	.byte 230,231,232,233,234,235,236,237,238,239,240,241,242,243,244,245,230,231,232,233,234,235,236,237,238,239,240,241,242,243,244,245
	.byte 6,7,8,9,10,11,12,13,14,15,128,128,128,128,128,128,6,7,8,9,10,11,12,13,14,15,128,128,128,128,128,128
	/* funnel shift 27: IdxA, IdxB, IdxC */
	.byte 245,246,247,248,249,250,251,252,253,254,255,0,1,2,3,4,245,246,247,248,249,250,251,252,253,254,255,0,1,2,3,4
	.byte 229,230,231,232,233,234,235,236,237,238,239,240,241,242,243,244,229,230,231,232,233,234,235,236,237,238,239,240,241,242,243,244
	.byte 5,6,7,8,9,10,11,12,13,14,15,128,128,128,128,128,5,6,7,8,9,10,11,12,13,14,15,128,128,128,128,128
	/* funnel shift 28: IdxA, IdxB, IdxC */
	.byte 244,245,246,247,248,249,250,251,252,253,254,255,0,1,2,3,244,245,246,247,248,249,250,251,252,253,254,255,0,1,2,3
	.byte 228,229,230,231,232,233,234,235,236,237,238,239,240,241,242,243,228,229,230,231,232,233,234,235,236,237,238,239,240,241,242,243
	.byte 4,5,6,7,8,9,10,11,12,13,14,15,128,128,128,128,4,5,6,7,8,9,10,11,12,13,14,15,128,128,128,128
	/* funnel shift 29: IdxA, IdxB, IdxC */
	.byte 243,244,245,246,247,248,249,250,251,252,253,254,255,0,1,2,243,244,245,246,247,248,249,250,251,252,253,254,255,0,1,2
	.byte 227,228,229,230,231,232,233,234,235,236,237,238,239,240,241,242,227,228,229,230,231,232,233,234,235,236,237,238,239,240,241,242
	.byte 3,4,5,6,7,8,9,10,11,12,13,14,15,128,128,128,3,4,5,6,7,8,9,10,11,12,13,14,15,128,128,128
	/* funnel shift 30: IdxA, IdxB, IdxC */
	.byte 242,243,244,245,246,247,248,249,250,251,252,253,254,255,0,1,242,243,244,245,246,247,248,249,250,251,252,253,254,255,0,1
	.byte 226,227,228,229,230,231,232,233,234,235,236,237,238,239,240,241,226,227,228,229,230,231,232,233,234,235,236,237,238,239,240,241
	.byte 2,3,4,5,6,7,8,9,10,11,12,13,14,15,128,128,2,3,4,5,6,7,8,9,10,11,12,13,14,15,128,128
	/* funnel shift 31: IdxA, IdxB, IdxC */
	.byte 241,242,243,244,245,246,247,248,249,250,251,252,253,254,255,0,241,242,243,244,245,246,247,248,249,250,251,252,253,254,255,0
	.byte 225,226,227,228,229,230,231,232,233,234,235,236,237,238,239,240,225,226,227,228,229,230,231,232,233,234,235,236,237,238,239,240
	.byte 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,128,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,128
