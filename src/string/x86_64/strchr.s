/*
 * AVX2 (x86-64-v3) strchr for x86_64.
 *
 * Mirrors the generic C version: run __strchrnul (the AVX2
 * implementation in strchrnul.s) and return its result when
 * the byte there is (unsigned char)c, NULL otherwise.  This
 * gives the required semantics for free: strchr(s, '\0')
 * returns a pointer to the terminating zero (the byte at the
 * __strchrnul result is '\0' == (unsigned char)c), and c is
 * truncated to unsigned char.
 *
 * ABI: System V AMD64.  vzeroupper before ret (the callee
 * already executed it; emitting it again is harmless and
 * keeps the rule uniform for every ret in these files).
 */
	.text
	.p2align 4
	.global strchr
	.type strchr,@function
strchr:
	push %rbx
	movzbl %sil,%ebx
	call __strchrnul
	cmpb %bl,(%rax)
	je .Lfound
	xor %eax,%eax
.Lfound:
	vzeroupper
	pop %rbx
	ret
	.size strchr,.-strchr
