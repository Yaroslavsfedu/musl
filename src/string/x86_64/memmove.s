/*
 * memmove entry point.  The implementation lives in memcpy.s
 * (single module, shared tiny/small/large paths):
 *
 *   n <= 256          -> __memcpy_fwd: the tiny and small paths load
 *                        every source byte into registers before the
 *                        first store, so any overlap is safe without
 *                        a direction branch.
 *   dst <= src        -> __memcpy_fwd (forward copy; also covers
 *   dst >= src + n       non-overlapping ranges in both directions).
 *   otherwise         -> __memmove_bwd: overlapping, dst > src,
 *                        backward copy for n > 256.
 */
	.global memmove
	.hidden __memcpy_fwd
	.hidden __memmove_bwd
	.type memmove,@function
memmove:
	mov %rdi,%rax
	cmp $256,%rdx
	jbe __memcpy_fwd
	cmp %rsi,%rdi
	jbe __memcpy_fwd
	mov %rsi,%r8
	add %rdx,%r8
	cmp %r8,%rdi
	jae __memcpy_fwd
	jmp __memmove_bwd
