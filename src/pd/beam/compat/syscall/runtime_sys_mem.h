#ifndef CHRYSOPOLIS_RUNTIME_SYS_MEM_H
#define CHRYSOPOLIS_RUNTIME_SYS_MEM_H 1

#include "runtime_mem_stats.h"

#include <stdbool.h>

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
 *   mem_mmap      result, length (saturated at UINT32_MAX) in the low 32
 *                 bits and flags in the high 32
 *   mem_munmap    result, length
 *   mem_mprotect  result, length
 * Values are stored as int64_t. One above INT64_MAX converts as the target
 * does (two's complement), and a reader takes the bits back as unsigned.
 *
 * /dev/chrysomem, O_RDONLY, every image: each open yields one ArenaStatus
 * record (chryso_arena_status, 256 bytes), then EOF. Reopen to read again.
 * Short buffer -EMSGSIZE, any other access mode -EACCES. Reading makes no
 * memory syscall, so it does not move the counters it reports.
 */

/* The counters for this incarnation. */
[[__nodiscard__]] const runtime_mem_stats *runtime_mem_stats_current(void);

/* True for exactly "/dev/chrysomem" and "dev/chrysomem" (cwd is always "/").
 * Other spellings, such as "./dev/chrysomem", go to the filesystem. */
[[__nodiscard__]] bool runtime_mem_dev_handles_path(const char *path);

/* Open the arena device. -EACCES unless O_RDONLY. */
[[__nodiscard__]] int runtime_mem_dev_open(int flags);

#endif
