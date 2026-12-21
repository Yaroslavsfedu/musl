/*
 * FMA3/AVX2 (x86-64-v3) sincosf for x86_64.
 *
 * Computes the result in double precision and rounds once to
 * float at the end (the exhaustive bench/stress_math.c verifier
 * measures the exact maximum ULP error over all 2^32 float bit
 * patterns; see the commit message for the number).
 *
 * Method (chosen by measurement over the stock multi-tier
 * __sindf/__cosdf + __rem_pio2f call tree and over Taylor
 * degree-5 polynomials): for |x| <= 2^24 * pi/2 (bits
 * 0x4bc90fdb), reduce in double:
 *   n = rint(x * (2/pi)),   r = x - n*p1 - n*p2
 * with p1 + p2 = pi/2 to ~106 bits (two vfnmadd231sd steps).
 * A cheap |r| > pi/4 + 2^-42 check catches the rare case where
 * the rounded product lands n one step off the nearest integer
 * (error there is < 2^-27 for this range, so |n - n_true| <= 1);
 * the fixup recomputes r with n+-1 from the preserved x.
 * Remainder magnitude <= pi/4 is then fed to minimax
 * degree-4 polynomials in t = r^2 for sin(r)/r and cos(r)
 * (Remez-fitted; max errors 8.2e-12 and 1.3e-10, far below the
 * 0.5-ULP float rounding), evaluated with FMA Horner.  The
 * quadrant (n mod 4) selects sin/cos parts and signs with
 * branchless blendvpd/xorpd on masks derived from the low bits
 * of n, so there are no data-dependent branches on the hot path.
 * For |x| above the threshold the exact Payne-Hanek reduction
 * in __rem_pio2f supplies (n, r) and the same kernels finish.
 *
 * Specials: sinf(-0) = -0 (exact zero input is returned
 * unchanged), cosf(+-0) = 1, +-Inf and NaN go through
 * __math_invalidf (NaN result, FE_INVALID for +-Inf, quiet
 * propagation for NaN inputs).  Only scalar xmm VEX
 * instructions are used (no ymm state, no vzeroupper needed).
 */
 	.text
	.p2align 4
	.global sincosf
	.type sincosf,@function
sincosf:
	push %rbx
	push %r12
	mov %rdi,%rbx
	mov %rsi,%r12
	movd %xmm0,%eax
	mov %eax,%edx
	and $0x7fffffff,%edx
	cmp $0x7f800000,%edx
	jae .Lbig
	cmp $1271467995,%edx
	ja .Lrem
	test %edx,%edx
	je .Lzero
	vcvtss2sd %xmm0,%xmm0,%xmm0
	vmulsd .Lc2pi(%rip),%xmm0,%xmm1
	vroundsd $0,%xmm1,%xmm1,%xmm1
	vcvttsd2si %xmm1,%rax
	vmovapd %xmm0,%xmm5
	vfnmadd231sd .Lp1(%rip),%xmm1,%xmm5
	vfnmadd231sd .Lp2(%rip),%xmm1,%xmm5
	vmovapd %xmm5,%xmm7
	vandpd .Labsm(%rip),%xmm7,%xmm7
	vucomisd .Ldett(%rip),%xmm7
	ja .Ladj
.Lcommon:
	vmulsd %xmm5,%xmm5,%xmm2
	vmovsd .Ls4(%rip),%xmm3
	vfmadd213sd .Ls3(%rip),%xmm2,%xmm3
	vfmadd213sd .Ls2(%rip),%xmm2,%xmm3
	vfmadd213sd .Ls1(%rip),%xmm2,%xmm3
	vfmadd213sd .Ls0(%rip),%xmm2,%xmm3
	vmovsd .Lc4(%rip),%xmm4
	vfmadd213sd .Lc3(%rip),%xmm2,%xmm4
	vfmadd213sd .Lc2(%rip),%xmm2,%xmm4
	vfmadd213sd .Lc1(%rip),%xmm2,%xmm4
	vfmadd213sd .Lc0(%rip),%xmm2,%xmm4
	vmulsd %xmm3,%xmm5,%xmm6
	mov %eax,%ecx
	and $1,%ecx
	neg %rcx
	vmovq %rcx,%xmm7
	vblendvpd %xmm7,%xmm4,%xmm6,%xmm5
	vblendvpd %xmm7,%xmm6,%xmm4,%xmm6
	mov %eax,%ecx
	shr $1,%ecx
	and $1,%ecx
	shl $63,%rcx
	vmovq %rcx,%xmm7
	vxorpd %xmm7,%xmm5,%xmm5
	mov %eax,%ecx
	shr $1,%ecx
	xor %eax,%ecx
	and $1,%ecx
	shl $63,%rcx
	vmovq %rcx,%xmm7
	vxorpd %xmm7,%xmm6,%xmm6
	vcvtsd2ss %xmm5,%xmm5,%xmm0
	vmovss %xmm0,0(%rbx)
	vcvtsd2ss %xmm6,%xmm6,%xmm0
	vmovss %xmm0,0(%r12)
	jmp .Ldone
.Ladj:
	vpxor %xmm7,%xmm7,%xmm7
	vucomisd %xmm7,%xmm5
	ja .Ladjpos
	vsubsd .Lone(%rip),%xmm1,%xmm1
	dec %rax
	jmp .Lrecomp
.Ladjpos:
	vaddsd .Lone(%rip),%xmm1,%xmm1
	inc %rax
.Lrecomp:
	vmovapd %xmm0,%xmm5
	vfnmadd231sd .Lp1(%rip),%xmm1,%xmm5
	vfnmadd231sd .Lp2(%rip),%xmm1,%xmm5
	jmp .Lcommon
.Lrem:
	sub $8,%rsp
	lea 0(%rsp),%rdi
	call __rem_pio2f
	cltq
	vmovsd (%rsp),%xmm5
	add $8,%rsp
	jmp .Lcommon
.Lbig:
	sub $8,%rsp
	call __math_invalidf
	add $8,%rsp
	vmovss %xmm0,0(%rbx)
	vmovss %xmm0,0(%r12)
	jmp .Ldone
.Lzero:
	vmovss %xmm0,0(%rbx)
	vmovss .Lonef(%rip),%xmm0
	vmovss %xmm0,0(%r12)
	jmp .Ldone
.Ldone:
	pop %r12
	pop %rbx
	ret
	.section .rodata
	.p2align 3
.Lc2pi: .quad 0x3fe45f306dc9c883
.Lp1: .quad 0x3ff921fb54442d18
.Lp2: .quad 0x3c91a62633145c07
.Ldett: .quad 0x3fe921fb54443518
.Labsm: .quad 0x7fffffffffffffff
.Lone: .quad 0x3ff0000000000000
.Lonef: .long 0x3f800000
.Ls0: .quad 0x3fefffffffffc950
.Ls1: .quad 0xbfc5555554f9f5eb
.Ls2: .quad 0x3f811110ae005abe
.Ls3: .quad 0xbf2a0116365ff623
.Ls4: .quad 0x3ec6d3e0fc96bce4
.Lc0: .quad 0x3fefffffffff0607
.Lc1: .quad 0xbfdffffffe7fadac
.Lc2: .quad 0x3fa5555463fb0a0b
.Lc3: .quad 0xbf56c0b92dbbb5ee
.Lc4: .quad 0x3ef99e2db724ff2a
