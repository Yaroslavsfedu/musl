/*
 * AVX2 (x86-64-v3) strnlen for x86_64.
 *
 * Page safety: same scheme as strlen (32-byte aligned blocks
 * only, first block contains s[0] and is the only block that
 * can straddle the start of the valid range).  Counting is
 * done in the aligned domain: total = (s&31) + n is the number
 * of valid bytes from the aligned base.  full = total/32 whole
 * blocks are scanned unmasked; the remaining tail block (if
 * any) is masked above total&31; when everything sits in the
 * first block, lanes below s&31 and above total are both
 * masked off.  The tail block is loaded only when it holds at
 * least one valid byte (total&31 != 0), hence it lies in the
 * page of s[n-1] and the aligned load cannot fault.  An
 * overflowing total (n close to SIZE_MAX) is treated as
 * unbounded, which is exact in practice since no string in
 * memory can be that long.
 *
 * ABI: System V AMD64.  vzeroupper before every ret.
 */
	.text
	.p2align 4
	.global strnlen
	.type strnlen,@function
strnlen:
	test %rsi,%rsi
	je .Lzero
	mov %rdi,%rax
	and $-32,%rax
	mov %edi,%ecx
	and $31,%ecx
	mov %rcx,%r8
	add %rsi,%r8
	jnc .Lok
	movabs $-1,%r8
.Lok:
	mov %r8,%r9
	shr $5,%r9
	vpxor %ymm13,%ymm13,%ymm13
	vpcmpeqb %ymm15,%ymm15,%ymm15
	vmovdqu .Lramp(%rip),%ymm14
	vpbroadcastb %ecx,%ymm12
	vpcmpgtb %ymm14,%ymm12,%ymm12
	test %r9,%r9
	jne .Lfirst
	mov %r8d,%edx
	vpbroadcastb %edx,%ymm11
	vpcmpgtb %ymm14,%ymm11,%ymm11
	vpxor %ymm15,%ymm11,%ymm11
	vpor %ymm11,%ymm12,%ymm12
.Lfirst:
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpandn %ymm2,%ymm12,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	jne .Lfound
	test %r9,%r9
	je .Lretn
	add $32,%rax
	dec %r9
	je .Ltail
	.p2align 4
.Lloop:
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	jne .Lfound
	add $32,%rax
	dec %r9
	jne .Lloop
.Ltail:
	mov %r8d,%ecx
	and $31,%ecx
	test %ecx,%ecx
	je .Lretn
	vpbroadcastb %ecx,%ymm12
	vpcmpgtb %ymm14,%ymm12,%ymm12
	vpxor %ymm15,%ymm12,%ymm12
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpandn %ymm2,%ymm12,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	jne .Lfound
.Lretn:
	mov %rsi,%rax
	vzeroupper
	ret
.Lfound:
	tzcnt %edx,%edx
	lea (%rax,%rdx,1),%rax
	sub %rdi,%rax
	vzeroupper
	ret
.Lzero:
	xor %eax,%eax
	vzeroupper
	ret
	.size strnlen,.-strnlen

	.section .rodata
	.p2align 5
.Lramp:
	.byte 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
	.byte 16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
