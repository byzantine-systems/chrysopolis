/*
 * Memory syscall observation and /dev/chrysomem (runtime_sys_mem.h).
 * Measurement only: every handler returns exactly what the displaced libc
 * handler returned, so the arena's behaviour is the upstream bump
 * allocator's.
 */
#include "runtime_sys_mem.h"
#include "runtime_config.h"
#include "runtime_ctl_device.h"
#include "runtime_fd.h"
#include "runtime_restart.h"
#include "runtime_syscall_handlers.h"
#include "runtime_trace.h"

#include <runtime_abi.h>

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

/* The record's bytes are handed out as they lie in memory. That is sound only
 * because the generated header pins every offset and the target is
 * little-endian, as the wire format is. */
static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__,
              "ArenaStatus is copied out in wire layout");

static_assert(sizeof(chryso_arena_status) == 256 &&
                  offsetof(chryso_arena_status, reserved) + 88 == 256,
              "the record handed out is the pinned 256 bytes, reserved last");
static_assert(runtime_mem_enomem == ENOMEM,
              "the pure unit's ENOMEM is the libc's");

/* The arena's page size, as LionsOS mem.c rounds mmap lengths. */
static constexpr uint64_t arena_page_size = 4096;
static_assert(BEAM_HEAP_SIZE % arena_page_size == 0);

/* Cooperative cothreads on one core: a handler runs to completion. */
static runtime_mem_stats mem_stats;
static muslcsys_syscall_t previous[runtime_mem_call_count];

/* A length fits the trace record's low 32 bits because the arena does. */
static_assert(BEAM_HEAP_SIZE <= UINT32_MAX);

/* A new call must get a trace kind, never a silent zero entry. */
static_assert(runtime_mem_call_count == 4);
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
  runtime_mem_stats_observe(&mem_stats, event, arena_page_size);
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
  /* A refused request can exceed the arena, so the length saturates. */
  const uint64_t traced_len = len > UINT32_MAX ? UINT32_MAX : len;
  const uint64_t packed = traced_len | ((uint64_t)(uint32_t)flags << 32);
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

/* Static, so a read neither allocates nor makes a memory syscall: the
 * snapshot does not move the counters it reports. */
static chryso_arena_status mem_record;

static ssize_t mem_read(void *data, size_t count, int fd) {
  fd_entry_t *e = posix_fd_entry(fd);
  if (e == nullptr || e->file_ptr < 0) {
    return -EBADF;
  }
  bool copy = false;
  switch (runtime_stat_read_decide(count, (uint64_t)e->file_ptr,
                                   sizeof mem_record)) {
  case runtime_stat_eof:
    return 0;
  case runtime_stat_short:
    return -EMSGSIZE;
  case runtime_stat_copy:
    copy = true;
    break;
  }
  /* A step outside the enumeration never copies. */
  if (!copy) {
    return -EIO;
  }
  /* One cothread step with no yield, so the counters are one snapshot. */
  runtime_mem_stats_encode(&mem_stats, (uint64_t)beam_heap_start,
                           BEAM_HEAP_SIZE, beam_restart_generation(),
                           &mem_record);
  memcpy(data, &mem_record, sizeof mem_record);
  e->file_ptr = (off_t)sizeof mem_record;
  return (ssize_t)sizeof mem_record;
}

/* io.c calls fstat without a null check, so it must be set. */
static int mem_fstat(int fd, struct stat *st) {
  (void)fd;
  *st = (struct stat){.st_mode = S_IFCHR | 0444,
                      .st_nlink = 1,
                      .st_size = (off_t)sizeof mem_record};
  return 0;
}

bool runtime_mem_dev_handles_path(const char *path) {
  return path != nullptr && (strcmp(path, "/dev/chrysomem") == 0 ||
                             strcmp(path, "dev/chrysomem") == 0);
}

int runtime_mem_dev_open(int flags) {
  if ((flags & O_ACCMODE) != O_RDONLY) {
    return -EACCES;
  }
  return runtime_fd_alloc(mem_read, nullptr, mem_fstat, O_RDONLY);
}
