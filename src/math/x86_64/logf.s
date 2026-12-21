/*
 * FMA3/AVX2/BMI1 (x86-64-v3) logf for x86_64.
 *
 * Computes log(x) in double precision and rounds once to float
 * at the end (the exhaustive bench/stress_math.c verifier
 * measures the exact maximum ULP error over all 2^32 float bit
 * patterns; see the commit message for the number).
 *
 * Method (chosen by measurement over a plain degree-4 Horner
 * form, a table-free atanh form, and smaller tables): with
 * x = m * 2^k, m in [1,2), a 128-entry table indexed by the top
 * 7 fraction bits holds, per centre c = 1 + (i+1/2)/128, the
 * doubles invc = 1/c and logc = log(c) (separate arrays so the
 * index needs no shift for the scaled addressing).  Then
 *   r = fma(m, invc, -1),  |r| <= 0.0039,
 *   log(x) = k*ln2 + logc + log1p(r),
 *   log1p(r) = r + r^2 * Q(r),
 *   Q(r) = -1/2 + r/3 - r^2/4 + r^3/5   (Taylor, Horner in FMA).
 * The factored form keeps the serial FMA chain at 3 (Q) + 1
 * (final r^2*Q + y0 + r) instead of 5 for plain Horner; the
 * y0 = logc + k*ln2 part is evaluated in parallel with Q.
 * Truncation is r^6/6 <= 5.8e-16 absolute, negligible also for
 * x next to 1 where the result is tiny (logf(1) itself returns
 * +0 exactly, like the C version).  Subnormal inputs are
 * normalised with lzcnt (the C version multiplies by 2^23).
 *
 * Specials follow IEEE-754 via the usual helpers:
 * +-0 -> -Inf (__math_divzerof, FE_DIVBYZERO), x < 0 or NaN ->
 * NaN (__math_invalidf, FE_INVALID for negatives), +Inf -> +Inf.
 * Only scalar xmm VEX instructions are used (no ymm state, no
 * vzeroupper needed).
 */
	.text
	.p2align 4
	.global logf
	.type logf,@function
logf:
	movd %xmm0,%eax
	mov %eax,%edx
	and $0x7fffffff,%edx
	cmp $0x7f800000,%edx
	jae .Lbig
	test %edx,%edx
	jnz .Lnonzero
.Ldivzero:
	mov $1,%edi
	jmp __math_divzerof
.Lisone:
	xorps %xmm0,%xmm0
	ret
.Lnonzero:
	test %eax,%eax
	js __math_invalidf
	cmp $0x3f800000,%edx
	je .Lisone
	cmp $0x00800000,%edx
	jb .Lsubnormal
	mov %eax,%r8d
	shr $23,%r8d
	and $0xff,%r8d
	sub $127,%r8d
	jmp .Lmain
.Lbig:
	cmp $0x7f800000,%edx
	jne .Linvalid
	test %eax,%eax
	js .Linvalid
	ret
.Linvalid:
	jmp __math_invalidf
.Lsubnormal:
	mov %edx,%r10d
	lzcnt %edx,%edx
	mov %edx,%r8d
	add $118,%r8d
	neg %r8d
	mov %edx,%ecx
	sub $8,%ecx
	shl %cl,%r10d
	and $0x7fffff,%r10d
	mov %r10d,%edx
.Lmain:
	mov %edx,%ecx
	and $0x7fffff,%ecx
	shr $16,%ecx
	lea .Linvc(%rip),%r9
	lea .Llogc(%rip),%r10
	vmovsd (%r9,%rcx,8),%xmm1
	vmovsd (%r10,%rcx,8),%xmm2
	mov %edx,%ecx
	and $0x7fffff,%ecx
	shl $29,%rcx
	movabs $0x3ff0000000000000,%rdx
	or %rdx,%rcx
	vmovq %rcx,%xmm0
	vfmadd213sd .Lneg1(%rip),%xmm1,%xmm0
	vcvtsi2sd %r8d,%xmm3,%xmm3
	vfmadd231sd .Lln2(%rip),%xmm3,%xmm2
	vaddsd %xmm0,%xmm2,%xmm2
	vmulsd %xmm0,%xmm0,%xmm4
	vmovsd .La3(%rip),%xmm3
	vfmadd213sd .La2(%rip),%xmm0,%xmm3
	vfmadd213sd .La1(%rip),%xmm0,%xmm3
	vfmadd213sd .La0(%rip),%xmm0,%xmm3
	vfmadd231sd %xmm4,%xmm3,%xmm2
	vcvtsd2ss %xmm2,%xmm2,%xmm0
	ret
	.section .rodata
	.p2align 4
.Linvc:
	.quad 0x3fefe01fe01fe020
	.quad 0x3fefa11caa01fa12
	.quad 0x3fef6310aca0dbb5
	.quad 0x3fef25f644230ab5
	.quad 0x3feee9c7f8458e02
	.quad 0x3feeae807aba01eb
	.quad 0x3fee741aa59750e4
	.quad 0x3fee3a9179dc1a73
	.quad 0x3fee01e01e01e01e
	.quad 0x3fedca01dca01dca
	.quad 0x3fed92f2231e7f8a
	.quad 0x3fed5cac807572b2
	.quad 0x3fed272ca3fc5b1a
	.quad 0x3fecf26e5c44bfc6
	.quad 0x3fecbe6d9601cbe7
	.quad 0x3fec8b265afb8a42
	.quad 0x3fec5894d10d4986
	.quad 0x3fec26b5392ea01c
	.quad 0x3febf583ee868d8b
	.quad 0x3febc4fd65883e7b
	.quad 0x3feb951e2b18ff23
	.quad 0x3feb65e2e3beee05
	.quad 0x3feb37484ad806ce
	.quad 0x3feb094b31d922a4
	.quad 0x3feadbe87f94905e
	.quad 0x3feaaf1d2f87ebfd
	.quad 0x3fea82e65130e159
	.quad 0x3fea574107688a4a
	.quad 0x3fea2c2a87c51ca0
	.quad 0x3fea01a01a01a01a
	.quad 0x3fe9d79f176b682d
	.quad 0x3fe9ae24ea5510da
	.quad 0x3fe9852f0d8ec0ff
	.quad 0x3fe95cbb0be377ae
	.quad 0x3fe934c67f9b2ce6
	.quad 0x3fe90d4f120190d5
	.quad 0x3fe8e6527af1373f
	.quad 0x3fe8bfce8062ff3a
	.quad 0x3fe899c0f601899c
	.quad 0x3fe87427bcc092b9
	.quad 0x3fe84f00c2780614
	.quad 0x3fe82a4a0182a4a0
	.quad 0x3fe8060180601806
	.quad 0x3fe7e225515a4f1d
	.quad 0x3fe7beb3922e017c
	.quad 0x3fe79baa6bb6398b
	.quad 0x3fe77908119ac60d
	.quad 0x3fe756cac201756d
	.quad 0x3fe734f0c541fe8d
	.quad 0x3fe713786d9c7c09
	.quad 0x3fe6f26016f26017
	.quad 0x3fe6d1a62681c861
	.quad 0x3fe6b1490aa31a3d
	.quad 0x3fe691473a88d0c0
	.quad 0x3fe6719f3601671a
	.quad 0x3fe6524f853b4aa3
	.quad 0x3fe63356b88ac0de
	.quad 0x3fe614b36831ae94
	.quad 0x3fe5f66434292dfc
	.quad 0x3fe5d867c3ece2a5
	.quad 0x3fe5babcc647fa91
	.quad 0x3fe59d61f123ccaa
	.quad 0x3fe5805601580560
	.quad 0x3fe56397ba7c52e2
	.quad 0x3fe54725e6bb82fe
	.quad 0x3fe52aff56a8054b
	.quad 0x3fe50f22e111c4c5
	.quad 0x3fe4f38f62dd4c9b
	.quad 0x3fe4d843bedc2c4c
	.quad 0x3fe4bd3edda68fe1
	.quad 0x3fe4a27fad76014a
	.quad 0x3fe4880522014880
	.quad 0x3fe46dce34596066
	.quad 0x3fe453d9e2c776ca
	.quad 0x3fe43a2730abee4d
	.quad 0x3fe420b5265e5951
	.quad 0x3fe40782d10e6566
	.quad 0x3fe3ee8f42a5af07
	.quad 0x3fe3d5d991aa75c6
	.quad 0x3fe3bd60d9232955
	.quad 0x3fe3a524387ac822
	.quad 0x3fe38d22d366088e
	.quad 0x3fe3755bd1c945ee
	.quad 0x3fe35dce5f9f2af8
	.quad 0x3fe34679ace01346
	.quad 0x3fe32f5ced6a1dfa
	.quad 0x3fe3187758e9ebb6
	.quad 0x3fe301c82ac40260
	.quad 0x3fe2eb4ea1fed14b
	.quad 0x3fe2d50a012d50a0
	.quad 0x3fe2bef98e5a3711
	.quad 0x3fe2a91c92f3c105
	.quad 0x3fe293725bb804a5
	.quad 0x3fe27dfa38a1ce4d
	.quad 0x3fe268b37cd60127
	.quad 0x3fe2539d7e9177b2
	.quad 0x3fe23eb79717605b
	.quad 0x3fe22a0122a0122a
	.quad 0x3fe21579804855e6
	.quad 0x3fe2012012012012
	.quad 0x3fe1ecf43c7fb84c
	.quad 0x3fe1d8f5672e4abd
	.quad 0x3fe1c522fc1ce059
	.quad 0x3fe1b17c67f2bae3
	.quad 0x3fe19e0119e0119e
	.quad 0x3fe18ab083902bdb
	.quad 0x3fe1778a191bd684
	.quad 0x3fe1648d50fc3201
	.quad 0x3fe151b9a3fdd5c9
	.quad 0x3fe13f0e8d344724
	.quad 0x3fe12c8b89edc0ac
	.quad 0x3fe11a3019a74826
	.quad 0x3fe107fbbe011080
	.quad 0x3fe0f5edfab325a2
	.quad 0x3fe0e40655826011
	.quad 0x3fe0d24456359e3a
	.quad 0x3fe0c0a7868b4171
	.quad 0x3fe0af2f722eecb5
	.quad 0x3fe09ddba6af8360
	.quad 0x3fe08cabb37565e2
	.quad 0x3fe07b9f29b8eae2
	.quad 0x3fe06ab59c7912fb
	.quad 0x3fe059eea0727586
	.quad 0x3fe04949cc1664c5
	.quad 0x3fe038c6b78247fc
	.quad 0x3fe02864fc7729e9
	.quad 0x3fe0182436517a37
	.quad 0x3fe0080402010080
.Llogc:
	.quad 0x3f6ff00aa2b10bc0
	.quad 0x3f87dc475f810a77
	.quad 0x3f93cea44346a575
	.quad 0x3f9b9fc027af9198
	.quad 0x3fa1b0d98923d980
	.quad 0x3fa58a5bafc8e4d5
	.quad 0x3fa95c830ec8e3eb
	.quad 0x3fad276b8adb0b52
	.quad 0x3fb075983598e471
	.quad 0x3fb253f62f0a1417
	.quad 0x3fb42edcbea646f0
	.quad 0x3fb60658a93750c4
	.quad 0x3fb7da766d7b12cd
	.quad 0x3fb9ab42462033ad
	.quad 0x3fbb78c82bb0eda1
	.quad 0x3fbd4313d66cb35d
	.quad 0x3fbf0a30c01162a6
	.quad 0x3fc0671512ca596e
	.quad 0x3fc14785846742ac
	.quad 0x3fc2266f190a5acb
	.quad 0x3fc303d718e47fd3
	.quad 0x3fc3dfc2b0ecc62a
	.quad 0x3fc4ba36f39a55e5
	.quad 0x3fc59338d9982086
	.quad 0x3fc66acd4272ad51
	.quad 0x3fc740f8f54037a5
	.quad 0x3fc815c0a14357eb
	.quad 0x3fc8e928de886d41
	.quad 0x3fc9bb362e7dfb83
	.quad 0x3fca8becfc882f19
	.quad 0x3fcb5b519e8fb5a4
	.quad 0x3fcc2968558c18c1
	.quad 0x3fccf6354e09c5dc
	.quad 0x3fcdc1bca0abec7d
	.quad 0x3fce8c0252aa5a60
	.quad 0x3fcf550a564b7b37
	.quad 0x3fd00e6c45ad501d
	.quad 0x3fd071b85fcd590d
	.quad 0x3fd0d46b579ab74b
	.quad 0x3fd136870293a8b0
	.quad 0x3fd1980d2dd4236f
	.quad 0x3fd1f8ff9e48a2f3
	.quad 0x3fd2596010df763a
	.quad 0x3fd2b9303ab89d25
	.quad 0x3fd31871c9544185
	.quad 0x3fd3772662bfd85b
	.quad 0x3fd3d54fa5c1f710
	.quad 0x3fd432ef2a04e814
	.quad 0x3fd49006804009d1
	.quad 0x3fd4ec973260026a
	.quad 0x3fd548a2c3add263
	.quad 0x3fd5a42ab0f4cfe2
	.quad 0x3fd5ff3070a793d4
	.quad 0x3fd659b57303e1f3
	.quad 0x3fd6b3bb2235943e
	.quad 0x3fd70d42e2789236
	.quad 0x3fd7664e1239dbcf
	.quad 0x3fd7bede0a37afc0
	.quad 0x3fd816f41da0d496
	.quad 0x3fd86e919a330ba0
	.quad 0x3fd8c5b7c858b48b
	.quad 0x3fd91c67eb45a83e
	.quad 0x3fd972a341135158
	.quad 0x3fd9c86b02dc0863
	.quad 0x3fda1dc064d5b995
	.quad 0x3fda72a4966bd9ea
	.quad 0x3fdac718c258b0e4
	.quad 0x3fdb1b1e0ebdfc5b
	.quad 0x3fdb6eb59d3cf35e
	.quad 0x3fdbc1e08b0dad0a
	.quad 0x3fdc149ff115f027
	.quad 0x3fdc66f4e3ff6ff8
	.quad 0x3fdcb8e0744d7aca
	.quad 0x3fdd0a63ae721e64
	.quad 0x3fdd5b7f9ae2c684
	.quad 0x3fddac353e2c5954
	.quad 0x3fddfc859906d5b5
	.quad 0x3fde4c71a8687704
	.quad 0x3fde9bfa659861f5
	.quad 0x3fdeeb20c640ddf4
	.quad 0x3fdf39e5bc811e5c
	.quad 0x3fdf884a36fe9ec2
	.quad 0x3fdfd64f20f61572
	.quad 0x3fe011fab125ff8a
	.quad 0x3fe0389eefce633b
	.quad 0x3fe05f14bd26459c
	.quad 0x3fe0855c884b450e
	.quad 0x3fe0ab76bece14d2
	.quad 0x3fe0d163ccb9d6b8
	.quad 0x3fe0f7241c9b497d
	.quad 0x3fe11cb81787ccf8
	.quad 0x3fe1422025243d45
	.quad 0x3fe1675cababa60e
	.quad 0x3fe18c6e0ff5cf06
	.quad 0x3fe1b154b57da29f
	.quad 0x3fe1d610fe677003
	.quad 0x3fe1faa34b87094c
	.quad 0x3fe21f0bfc65beec
	.quad 0x3fe2434b6f483934
	.quad 0x3fe26762013430e0
	.quad 0x3fe28b500df60783
	.quad 0x3fe2af15f02640ad
	.quad 0x3fe2d2b4012edc9e
	.quad 0x3fe2f62a99509546
	.quad 0x3fe3197a0fa7fe6a
	.quad 0x3fe33ca2ba328995
	.quad 0x3fe35fa4edd36ea0
	.quad 0x3fe38280fe58797f
	.quad 0x3fe3a5373e7ebdfa
	.quad 0x3fe3c7c7fff73206
	.quad 0x3fe3ea33936b2f5c
	.quad 0x3fe40c7a4880dce9
	.quad 0x3fe42e9c6ddf80bf
	.quad 0x3fe4509a5133bb0a
	.quad 0x3fe472743f33aaad
	.quad 0x3fe4942a83a2fc07
	.quad 0x3fe4b5bd6956e274
	.quad 0x3fe4d72d3a39fd00
	.quad 0x3fe4f87a3f5026e9
	.quad 0x3fe519a4c0ba3446
	.quad 0x3fe53aad05b99b7d
	.quad 0x3fe55b9354b40bcd
	.quad 0x3fe57c57f336f191
	.quad 0x3fe59cfb25fae87e
	.quad 0x3fe5bd7d30e71c73
	.quad 0x3fe5ddde57149923
	.quad 0x3fe5fe1edad18919
	.quad 0x3fe61e3efda46467
.Lneg1: .quad 0xbff0000000000000
.Lln2: .quad 0x3fe62e42fefa39ef
.La0: .quad 0xbfe0000000000000
.La1: .quad 0x3fd5555555555555
.La2: .quad 0xbfd0000000000000
.La3: .quad 0x3fc999999999999a
