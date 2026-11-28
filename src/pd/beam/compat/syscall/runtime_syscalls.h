#ifndef CHRYSOPOLIS_RUNTIME_SYSCALLS_H
#define CHRYSOPOLIS_RUNTIME_SYSCALLS_H 1

#include <stdbool.h>

/*
 * Install the syscall compatibility layer after libc_init() has populated its
 * syscall table and before RNG initialisation or ERTS startup. This has no
 * recoverable failure result and must run once per cold or restored boot:
 * libc_define_syscall asserts that every slot it fills is still empty.
 */
void runtime_syscalls_register(void);

/*
 * Initialise the arena and define brk, mmap, munmap and mprotect. Before
 * libc_init, which must then be given no heap so these slots stay ours.
 * False when beam_heap cannot hold the arena (a configuration fault), with
 * nothing defined.
 */
[[__nodiscard__]] bool runtime_syscalls_register_memory(void);

#endif
