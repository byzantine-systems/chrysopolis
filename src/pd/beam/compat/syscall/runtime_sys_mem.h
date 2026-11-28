#ifndef CHRYSOPOLIS_RUNTIME_SYS_MEM_H
#define CHRYSOPOLIS_RUNTIME_SYS_MEM_H 1

#include "runtime_mem_stats.h"

#include <stdbool.h>

/*
 * beam_server owns its arena. runtime_syscalls_register_memory defines the
 * four memory syscalls before libc_init, which then runs with no heap, so
 * LionsOS mem.c never runs and every allocation, the ones inside libc_init
 * included, goes through the pure arena (runtime_arena.h) over beam_heap:
 * freed pages are reused, MAP_FIXED is answered at its own address or
 * refused, and every page handed out readable, or committed from PROT_NONE,
 * is zeroed first. PROT_NONE reservations cost no zeroing. mremap stays
 * unregistered, so musl's realloc copies, then frees through munmap.
 *
 * Each call is also recorded in runtime_mem_stats and, in traced builds, the
 * trace ring. The arena, its bitmaps and the counters live in .bss, which a
 * BEAM restart zeroes, so each incarnation starts from an empty arena and the
 * counters count one incarnation. Under the bump law map_start - map_low ==
 * mapped_pages * page holds only in the CHRYSO_ARENA_BUMP control build.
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
 * record (chryso_arena_status, 256 bytes) with the arena's own view, then
 * EOF. Reopen to read again.
 * Short buffer -EMSGSIZE, any other access mode -EACCES. Reading makes no
 * memory syscall, so it does not move the counters it reports.
 */

/* Initialise the arena over beam_heap. False when the region's address or
 * size cannot hold one, a configuration fault. Before libc_init. */
[[__nodiscard__]] bool runtime_sys_mem_init(void);

/* The counters for this incarnation. */
[[__nodiscard__]] const runtime_mem_stats *runtime_mem_stats_current(void);

/* True for exactly "/dev/chrysomem" and "dev/chrysomem" (cwd is always "/").
 * Other spellings, such as "./dev/chrysomem", go to the filesystem. */
[[__nodiscard__]] bool runtime_mem_dev_handles_path(const char *path);

/* Open the arena device. -EACCES unless O_RDONLY. */
[[__nodiscard__]] int runtime_mem_dev_open(int flags);

#endif
