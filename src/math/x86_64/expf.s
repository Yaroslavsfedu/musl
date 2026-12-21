/*
 * FMA3/AVX2 (x86-64-v3) expf for x86_64.
 *
 * Computes exp(x) in double precision and rounds once to float
 * at the end, which keeps the error at ~0.50 ULP (the exhaustive
 * bench/stress_math.c verifier measures the exact maximum over
 * all 2^32 float bit patterns; it is < 1.0 ULP by a wide margin).
 *
 * Method (chosen by measurement over a Cody-Waite reduction with
 * a degree-7 polynomial and over a 32-entry table variant):
 * scaled argument reduction.  With N = 128,
 *   z = x * (N/ln2),  k = rint(z)  (magic-number rounding),
 *   r = z - k in [-1/2, 1/2],
 * and exp(x) = 2^(k/N) * exp(r * ln2/N).  The table holds
 * 2^(j/N) for j in [0, N) as doubles; the 2^floor(k/N) factor is
 * folded into the table double's exponent field with one integer
 * add.  exp(r * ln2/N) is a degree-3 Taylor polynomial in the
 * scaled variable r (coefficients (ln2/N)^j / j!), evaluated
 * with double FMA (vfmadd213sd); the truncation error at
 * |r| <= 1/2 is below 1e-11 relative, and the reduction error
 * (one mulsd rounding) contributes ~1e-14 relative.
 *
 * Special values follow IEEE-754 / C99: NaN propagates quietly
 * (quiet bit set, payload preserved), +Inf -> +Inf, -Inf -> +0,
 * overflow -> +Inf above the largest finite-result float
 * (bits 0x42b17217, via __math_oflowf), underflow -> +0 below
 * the most negative float with a nonzero result (bits
 * 0xc2cff1b4, via __math_uflowf), so errno=ERANGE behaviour
 * matches the C version; subnormal
 * results come from the final double->float conversion.
 *
 * Only scalar xmm VEX instructions are used, so no ymm state is
 * touched and no vzeroupper is needed.
 */
	.text
	.p2align 4
	.global expf
	.type expf,@function
expf:
	movd %xmm0,%eax
	mov %eax,%ecx
	and $0x7fffffff,%ecx
	cmp $0x7f800000,%ecx
	jae .Lspecial
	comiss .Lexp_hi(%rip),%xmm0
	ja .Loverflow
	comiss .Lexp_lo(%rip),%xmm0
	jb .Lunderflow
	/* Main path: |x| <= ~104, all finite. */
	vcvtss2sd %xmm0,%xmm0,%xmm0
	vmulsd .Linv128(%rip),%xmm0,%xmm1
	vaddsd .Lshift(%rip),%xmm1,%xmm2
	vmovq %xmm2,%rax
	vsubsd .Lshift(%rip),%xmm2,%xmm2
	vsubsd %xmm2,%xmm1,%xmm1
	mov %eax,%ecx
	and $127,%ecx
	lea .Ltab(%rip),%rdx
	mov (%rdx,%rcx,8),%rcx
	mov %eax,%r8d
	sar $7,%r8d
	shl $52,%r8
	add %r8,%rcx
	vmovq %rcx,%xmm5
	vmovsd .leck3(%rip),%xmm6
	vfmadd213sd .leck2(%rip),%xmm1,%xmm6
	vfmadd213sd .leck1(%rip),%xmm1,%xmm6
	vfmadd213sd .leck0(%rip),%xmm1,%xmm6
	vmulsd %xmm5,%xmm6,%xmm6
	vcvtsd2ss %xmm6,%xmm6,%xmm0
	ret
.Lspecial:
	cmp $0x7f800000,%ecx
	je .Linf_case
	or $0x400000,%eax
	movd %eax,%xmm0
	ret
.Linf_case:
	test %eax,%eax
	js .Lzero
	ret
.Loverflow:
	xor %edi,%edi
	jmp __math_oflowf
.Lunderflow:
	xor %edi,%edi
	jmp __math_uflowf
.Lzero:
	xorps %xmm0,%xmm0
	ret
	.section .rodata
	.p2align 3
.Ltab:
	.quad 0x3ff0000000000000
	.quad 0x3ff0163da9fb3335
	.quad 0x3ff02c9a3e778061
	.quad 0x3ff04315e86e7f85
	.quad 0x3ff059b0d3158574
	.quad 0x3ff0706b29ddf6de
	.quad 0x3ff0874518759bc8
	.quad 0x3ff09e3ecac6f383
	.quad 0x3ff0b5586cf9890f
	.quad 0x3ff0cc922b7247f7
	.quad 0x3ff0e3ec32d3d1a2
	.quad 0x3ff0fb66affed31b
	.quad 0x3ff11301d0125b51
	.quad 0x3ff12abdc06c31cc
	.quad 0x3ff1429aaea92de0
	.quad 0x3ff15a98c8a58e51
	.quad 0x3ff172b83c7d517b
	.quad 0x3ff18af9388c8dea
	.quad 0x3ff1a35beb6fcb75
	.quad 0x3ff1bbe084045cd4
	.quad 0x3ff1d4873168b9aa
	.quad 0x3ff1ed5022fcd91d
	.quad 0x3ff2063b88628cd6
	.quad 0x3ff21f49917ddc96
	.quad 0x3ff2387a6e756238
	.quad 0x3ff251ce4fb2a63f
	.quad 0x3ff26b4565e27cdd
	.quad 0x3ff284dfe1f56381
	.quad 0x3ff29e9df51fdee1
	.quad 0x3ff2b87fd0dad990
	.quad 0x3ff2d285a6e4030b
	.quad 0x3ff2ecafa93e2f56
	.quad 0x3ff306fe0a31b715
	.quad 0x3ff32170fc4cd831
	.quad 0x3ff33c08b26416ff
	.quad 0x3ff356c55f929ff1
	.quad 0x3ff371a7373aa9cb
	.quad 0x3ff38cae6d05d866
	.quad 0x3ff3a7db34e59ff7
	.quad 0x3ff3c32dc313a8e5
	.quad 0x3ff3dea64c123422
	.quad 0x3ff3fa4504ac801c
	.quad 0x3ff4160a21f72e2a
	.quad 0x3ff431f5d950a897
	.quad 0x3ff44e086061892d
	.quad 0x3ff46a41ed1d0057
	.quad 0x3ff486a2b5c13cd0
	.quad 0x3ff4a32af0d7d3de
	.quad 0x3ff4bfdad5362a27
	.quad 0x3ff4dcb299fddd0d
	.quad 0x3ff4f9b2769d2ca7
	.quad 0x3ff516daa2cf6642
	.quad 0x3ff5342b569d4f82
	.quad 0x3ff551a4ca5d920f
	.quad 0x3ff56f4736b527da
	.quad 0x3ff58d12d497c7fd
	.quad 0x3ff5ab07dd485429
	.quad 0x3ff5c9268a5946b7
	.quad 0x3ff5e76f15ad2148
	.quad 0x3ff605e1b976dc09
	.quad 0x3ff6247eb03a5585
	.quad 0x3ff6434634ccc320
	.quad 0x3ff6623882552225
	.quad 0x3ff68155d44ca973
	.quad 0x3ff6a09e667f3bcd
	.quad 0x3ff6c012750bdabf
	.quad 0x3ff6dfb23c651a2f
	.quad 0x3ff6ff7df9519484
	.quad 0x3ff71f75e8ec5f74
	.quad 0x3ff73f9a48a58174
	.quad 0x3ff75feb564267c9
	.quad 0x3ff780694fde5d3f
	.quad 0x3ff7a11473eb0187
	.quad 0x3ff7c1ed0130c132
	.quad 0x3ff7e2f336cf4e62
	.quad 0x3ff80427543e1a12
	.quad 0x3ff82589994cce13
	.quad 0x3ff8471a4623c7ad
	.quad 0x3ff868d99b4492ed
	.quad 0x3ff88ac7d98a6699
	.quad 0x3ff8ace5422aa0db
	.quad 0x3ff8cf3216b5448c
	.quad 0x3ff8f1ae99157736
	.quad 0x3ff9145b0b91ffc6
	.quad 0x3ff93737b0cdc5e5
	.quad 0x3ff95a44cbc8520f
	.quad 0x3ff97d829fde4e50
	.quad 0x3ff9a0f170ca07ba
	.quad 0x3ff9c49182a3f090
	.quad 0x3ff9e86319e32323
	.quad 0x3ffa0c667b5de565
	.quad 0x3ffa309bec4a2d33
	.quad 0x3ffa5503b23e255d
	.quad 0x3ffa799e1330b358
	.quad 0x3ffa9e6b5579fdbf
	.quad 0x3ffac36bbfd3f37a
	.quad 0x3ffae89f995ad3ad
	.quad 0x3ffb0e07298db666
	.quad 0x3ffb33a2b84f15fb
	.quad 0x3ffb59728de5593a
	.quad 0x3ffb7f76f2fb5e47
	.quad 0x3ffba5b030a1064a
	.quad 0x3ffbcc1e904bc1d2
	.quad 0x3ffbf2c25bd71e09
	.quad 0x3ffc199bdd85529c
	.quad 0x3ffc40ab5fffd07a
	.quad 0x3ffc67f12e57d14b
	.quad 0x3ffc8f6d9406e7b5
	.quad 0x3ffcb720dcef9069
	.quad 0x3ffcdf0b555dc3fa
	.quad 0x3ffd072d4a07897c
	.quad 0x3ffd2f87080d89f2
	.quad 0x3ffd5818dcfba487
	.quad 0x3ffd80e316c98398
	.quad 0x3ffda9e603db3285
	.quad 0x3ffdd321f301b460
	.quad 0x3ffdfc97337b9b5f
	.quad 0x3ffe264614f5a129
	.quad 0x3ffe502ee78b3ff6
	.quad 0x3ffe7a51fbc74c83
	.quad 0x3ffea4afa2a490da
	.quad 0x3ffecf482d8e67f1
	.quad 0x3ffefa1bee615a27
	.quad 0x3fff252b376bba97
	.quad 0x3fff50765b6e4540
	.quad 0x3fff7bfdad9cbe14
	.quad 0x3fffa7c1819e90d8
	.quad 0x3fffd3c22b8f71f1
.Linv128: .quad 0x40671547652b82fe
.Lshift: .quad 0x4338000000000000
.leck3: .quad 0x3e5c6b08d704a0c0
.leck2: .quad 0x3eeebfbdff82c58f
.leck1: .quad 0x3f762e42fefa39ef
.leck0: .quad 0x3ff0000000000000
	.p2align 2
.Lexp_hi: .long 0x42b17217
.Lexp_lo: .long 0xc2cff1b4
