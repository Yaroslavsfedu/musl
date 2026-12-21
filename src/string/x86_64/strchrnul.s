/*
 * AVX2 (x86-64-v3) __strchrnul / strchrnul for x86_64.
 *
 * __strchrnul is musl's hidden internal workhorse (declared in
 * src/include/string.h, used by getenv/setenv/locale/realpath
 * and by strchr); the public strchrnul is a weak alias of it,
 * exactly like in the generic C version, so both symbols must
 * be provided here.
 *
 * The scan looks for (byte == c) OR (byte == 0) in each block:
 * the first hit of either kind is the correct result for
 * __strchrnul (pointer to the character, or to the terminator
 * when the character is absent).  c is truncated to
 * (unsigned char) first; c == 0 takes the strlen-style path
 * and returns a pointer to the terminating zero.
 *
 * Page safety: aligned 32-byte blocks only (first block
 * contains s[0]), low lanes of the first block masked off with
 * a vpcmpgtb ramp mask.  No load can cross a page boundary
 * before the terminator or the target byte has been found.
 *
 * ABI: System V AMD64.  vzeroupper before every ret.
 */
	.text
	.p2align 4
	.global __strchrnul
	.hidden __strchrnul
	.type __strchrnul,@function
__strchrnul:
	movzbl %sil,%r8d
	test %r8b,%r8b
	je .Lzero_char
	mov %rdi,%rax
	and $-32,%rax
	mov %edi,%ecx
	and $31,%ecx
	vpxor %ymm13,%ymm13,%ymm13
	vpbroadcastb %r8d,%ymm7
	vpcmpeqb %ymm15,%ymm15,%ymm15
	vmovdqu .Lramp(%rip),%ymm12
	vpbroadcastb %ecx,%ymm14
	vpcmpgtb %ymm12,%ymm14,%ymm14
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpcmpeqb %ymm1,%ymm7,%ymm3
	vpor %ymm3,%ymm2,%ymm2
	vpandn %ymm2,%ymm14,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	jne .Lfound
	add $32,%rax
	.p2align 4
.Lloop:
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpcmpeqb %ymm1,%ymm7,%ymm3
	vpor %ymm3,%ymm2,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	je .Lnext
.Lfound:
	tzcnt %edx,%edx
	lea (%rax,%rdx,1),%rax
	vzeroupper
	ret
	.p2align 4
.Lnext:
	add $32,%rax
	jmp .Lloop
.Lzero_char:
	mov %rdi,%rax
	and $-32,%rax
	mov %edi,%ecx
	and $31,%ecx
	vpxor %ymm13,%ymm13,%ymm13
	vpcmpeqb %ymm15,%ymm15,%ymm15
	vmovdqu .Lramp(%rip),%ymm12
	vpbroadcastb %ecx,%ymm14
	vpcmpgtb %ymm12,%ymm14,%ymm14
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpandn %ymm2,%ymm14,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	jne .Lfound
	add $32,%rax
	.p2align 4
.Lloopz:
	vmovdqa (%rax),%ymm1
	vpcmpeqb %ymm1,%ymm13,%ymm2
	vpmovmskb %ymm2,%edx
	test %edx,%edx
	je .Lnextz
	jmp .Lfound
	.p2align 4
.Lnextz:
	add $32,%rax
	jmp .Lloopz
	.size __strchrnul,.-__strchrnul

	.global strchrnul
	.weak strchrnul
	.set strchrnul,__strchrnul

	.section .rodata
	.p2align 5
.Lramp:
	.byte 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
	.byte 16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
