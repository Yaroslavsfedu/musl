/*
 * AVX2 (x86-64-v3) strlen for x86_64.
 *
 * Page-safety scheme (the classic one): align the pointer down
 * to 32 bytes and load only whole 32-byte aligned blocks with
 * vmovdqa.  A 32-byte aligned block can never cross a 4 KiB
 * page boundary, and the first block contains s[0], so no load
 * can touch an unmapped page before the terminating zero has
 * been found.  Bytes before s in the first block are masked
 * off: the mask (0xff in lanes below s&31) is built with
 * vpcmpgtb against a [0..31] ramp constant, because AVX2 has
 * no register-count form of vpslldq.  The scan itself is
 * vpcmpeqb against zero + vpmovmskb + tzcnt (BMI1).
 *
 * ABI: System V AMD64.  rdi is preserved (needed for the final
 * subtraction).  vzeroupper is executed before every ret.
 */
	.text
	.p2align 4
	.global strlen
	.type strlen,@function
strlen:
	mov %rdi,%rax
	and $-32,%rax
	mov %edi,%ecx
	and $31,%ecx
	vpxor %ymm13,%ymm13,%ymm13
	vpcmpeqb %ymm15,%ymm15,%ymm15
	vmovdqa (%rax),%ymm1
	vpbroadcastb %ecx,%ymm14
	vmovdqu .Lramp(%rip),%ymm12
	vpcmpgtb %ymm12,%ymm14,%ymm14
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpandn %ymm2,%ymm14,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	jne .Lfound
	add $32,%rax
	.p2align 4
.Lloop:
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	je .Lnext
.Lfound:
	tzcnt %edx,%edx
	lea (%rax,%rdx,1),%rax
	sub %rdi,%rax
	vzeroupper
	ret
	.p2align 4
.Lnext:
	add $32,%rax
	jmp .Lloop
	.size strlen,.-strlen

	.section .rodata
	.p2align 5
.Lramp:
	.byte 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
	.byte 16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
