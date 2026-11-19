/*
 * Memory syscall observation (runtime_sys_mem.h). Measurement only: every
 * handler returns exactly what the displaced libc handler returned, so the
 * arena's behaviour is the upstream bump allocator's.
 */
#include "runtime_sys_mem.h"
#include "runtime_syscall_handlers.h"
#include "runtime_trace.h"

#include <runtime_abi.h>

#include <errno.h>
#include <stdint.h>
#include <sys/mman.h>

/* Cooperative cothreads on one core: a handler runs to completion. */
static runtime_mem_stats mem_stats;
static muslcsys_syscall_t previous[runtime_mem_call_count];

/* A length fits the trace record's low 32 bits because the arena does. */
static_assert(BEAM_HEAP_SIZE <= UINT32_MAX);

static const runtime_trace_event trace_kind[runtime_mem_call_count] = {
    [runtime_mem_brk] = runtime_trace_mem_brk,
    [runtime_mem_mmap] = runtime_trace_mem_mmap,
    [runtime_mem_munmap] = runtime_trace_mem_munmap,
    [runtime_mem_mprotect] = runtime_trace_mem_mprotect,
};

static long forward(runtime_mem_call call, va_list ap) {
  return previous[call] != nullptr ? previous[call](ap) : -ENOSYS;
}

static void observe(const runtime_mem_event *event, int64_t trace_b) {
  runtime_mem_stats_observe(&mem_stats, event);
  runtime_trace(trace_kind[event->call], (int64_t)event->result, trace_b);
}

long runtime_sys_mem_brk(va_list ap) {
  va_list copy;
  va_copy(copy, ap);
  const uint64_t request = (uint64_t)va_arg(ap, long);
  const long result = forward(runtime_mem_brk, copy);
  va_end(copy);
  observe(&(runtime_mem_event){.call = runtime_mem_brk,
                               .addr = request,
                               .result = result},
          (int64_t)request);
  return result;
}

long runtime_sys_mem_mmap(va_list ap) {
  va_list copy;
  va_copy(copy, ap);
  const uint64_t hint = (uint64_t)va_arg(ap, long);
  const uint64_t len = runtime_sys_arg_size(va_arg(ap, long));
  (void)va_arg(ap, long); /* prot */
  const int flags = runtime_sys_arg_int(va_arg(ap, long));
  const long result = forward(runtime_mem_mmap, copy);
  va_end(copy);
  const uint64_t packed =
      (len & UINT32_MAX) | ((uint64_t)(uint32_t)flags << 32);
  observe(&(runtime_mem_event){.call = runtime_mem_mmap,
                               .fixed = (flags & MAP_FIXED) != 0,
                               .addr = hint,
                               .len = len,
                               .result = result},
          (int64_t)packed);
  return result;
}

long runtime_sys_mem_munmap(va_list ap) {
  va_list copy;
  va_copy(copy, ap);
  const uint64_t addr = (uint64_t)va_arg(ap, long);
  const uint64_t len = runtime_sys_arg_size(va_arg(ap, long));
  const long result = forward(runtime_mem_munmap, copy);
  va_end(copy);
  observe(&(runtime_mem_event){.call = runtime_mem_munmap,
                               .addr = addr,
                               .len = len,
                               .result = result},
          (int64_t)len);
  return result;
}

long runtime_sys_mem_mprotect(va_list ap) {
  va_list copy;
  va_copy(copy, ap);
  const uint64_t addr = (uint64_t)va_arg(ap, long);
  const uint64_t len = runtime_sys_arg_size(va_arg(ap, long));
  const long result = forward(runtime_mem_mprotect, copy);
  va_end(copy);
  observe(&(runtime_mem_event){.call = runtime_mem_mprotect,
                               .addr = addr,
                               .len = len,
                               .result = result},
          (int64_t)len);
  return result;
}

void runtime_sys_mem_brk_chain(muslcsys_syscall_t p) {
  previous[runtime_mem_brk] = p;
}

void runtime_sys_mem_mmap_chain(muslcsys_syscall_t p) {
  previous[runtime_mem_mmap] = p;
}

void runtime_sys_mem_munmap_chain(muslcsys_syscall_t p) {
  previous[runtime_mem_munmap] = p;
}

void runtime_sys_mem_mprotect_chain(muslcsys_syscall_t p) {
  previous[runtime_mem_mprotect] = p;
}

const runtime_mem_stats *runtime_mem_stats_current(void) { return &mem_stats; }
