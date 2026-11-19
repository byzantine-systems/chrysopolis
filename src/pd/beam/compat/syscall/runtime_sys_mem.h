#ifndef CHRYSOPOLIS_RUNTIME_SYS_MEM_H
#define CHRYSOPOLIS_RUNTIME_SYS_MEM_H 1

#include "runtime_mem_stats.h"

/*
 * Observes the arena's memory syscalls without changing them. Each handler
 * (runtime_syscall_handlers.h) passes its arguments to the handler libc_init
 * installed (LionsOS mem.c), returns that handler's result unchanged, and
 * records the call in runtime_mem_stats and, in traced builds, the trace
 * ring.
 *
 * Registered with libc_redefine_syscall after libc_init, so allocations made
 * inside libc_init itself are not counted. The counters live in .bss, which a
 * BEAM restart zeroes, so they count one incarnation.
 *
 * Trace records (runtime_trace_ring.h), a and b per kind:
 *   mem_brk       result, requested break
 *   mem_mmap      result, length in the low 32 bits and flags in the high 32
 *   mem_munmap    result, length
 *   mem_mprotect  result, length
 */

/* The counters for this incarnation. */
[[__nodiscard__]] const runtime_mem_stats *runtime_mem_stats_current(void);

#endif
