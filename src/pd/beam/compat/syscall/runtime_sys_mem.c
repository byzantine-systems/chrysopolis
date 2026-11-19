/*
 * beam_server's memory syscalls and /dev/chrysomem (runtime_sys_mem.h).
 * The pure arena (runtime_arena.h) decides every brk, mmap, munmap and
 * mprotect over beam_heap. This file decodes the arguments, maps results to
 * errnos, zeroes what the arena says to zero, and records each call in
 * runtime_mem_stats and the trace ring.
 */
#include "runtime_sys_mem.h"
#include "runtime_arena.h"
#include "runtime_config.h"
#include "runtime_ctl_device.h"
#include "runtime_fd.h"
#include "runtime_restart.h"
#include "runtime_syscall_handlers.h"
#include "runtime_trace.h"

#include <runtime_abi.h>

#include <errno.h>
#include <fcntl.h>
#include <stdckdint.h>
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
                  offsetof(chryso_arena_status, reserved) + 48 == 256,
              "the record handed out is the pinned 256 bytes, reserved last");
static_assert(runtime_mem_enomem == ENOMEM,
              "the pure unit's ENOMEM is the libc's");

/* The arena's page size, as LionsOS mem.c rounds mmap lengths. */
static constexpr uint64_t arena_page_size = 4096;
static_assert(BEAM_HEAP_SIZE % arena_page_size == 0);
static constexpr size_t arena_words = BEAM_HEAP_SIZE / arena_page_size / 64;
static_assert(BEAM_HEAP_SIZE / arena_page_size % 64 == 0,
              "a whole number of bitmap words, so no tail bits");

/* .bss, so a BEAM restart zeroes them and every incarnation starts from an
 * empty arena. Nothing in it crosses a restart, which is sound because every
 * page is zeroed when handed out readable. Cooperative cothreads on one core:
 * a handler runs to completion. */
static runtime_arena arena;
static uint64_t arena_mapped[arena_words];
static uint64_t arena_none[arena_words];
static runtime_mem_stats mem_stats;

#ifdef CHRYSO_ARENA_BUMP
/* Present only in the negative-control build: arena-bump-absent checks that
 * no shipped beam_server carries it. */
[[__gnu__::__used__]] const char chryso_arena_bump[] = "arena-bump";
#endif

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

static void observe(const runtime_mem_event *event, int64_t trace_b) {
  runtime_mem_stats_observe(&mem_stats, event, arena_page_size);
  runtime_trace(trace_kind[event->call], (int64_t)event->result, trace_b);
}

/* The bytes are inside beam_heap: the arena only names pages it owns. */
static void zero(const runtime_arena_step *step) {
  if (step->zero_len != 0) {
    memset((void *)(uintptr_t)step->zero_from, 0, (size_t)step->zero_len);
  }
}

/* Linux's errnos for each refusal: EINVAL for a malformed request, ENOMEM
 * when the address space cannot hold it. munmap of a range it does not own
 * (the brk window, outside the arena) is EINVAL, as Linux gives for a range
 * outside the process's map. */
static long errno_of(runtime_mem_call call, runtime_arena_result r) {
  switch (r) {
  case runtime_arena_ok:
    return 0;
  case runtime_arena_zero_length:
  case runtime_arena_not_aligned:
    return -EINVAL;
  case runtime_arena_outside:
  case runtime_arena_overlaps_brk:
    return call == runtime_mem_munmap ? -EINVAL : -ENOMEM;
  case runtime_arena_not_mapped:
  case runtime_arena_exhausted:
    return -ENOMEM;
  }
  return -EINVAL;
}

bool runtime_sys_mem_init(void) {
  return runtime_arena_init(&arena, (uint64_t)beam_heap_start, BEAM_HEAP_SIZE,
                            arena_page_size, arena_mapped, arena_none,
                            arena_words) == runtime_arena_ok;
}

long runtime_sys_mem_brk(va_list ap) {
  const uint64_t request = (uint64_t)va_arg(ap, long);
  const runtime_arena_step step = runtime_arena_brk(&arena, request);
  /* Linux shape: the break, new on success and current on refusal. */
  const long result = (long)step.addr;
  observe(&(runtime_mem_event){.call = runtime_mem_brk,
                               .addr = request,
                               .result = result},
          (int64_t)request);
  return result;
}

long runtime_sys_mem_mmap(va_list ap) {
  const uint64_t hint = (uint64_t)va_arg(ap, long);
  const uint64_t len = runtime_sys_arg_size(va_arg(ap, long));
  const int prot = runtime_sys_arg_int(va_arg(ap, long));
  const int flags = runtime_sys_arg_int(va_arg(ap, long));
  const bool fixed = (flags & MAP_FIXED) != 0;
  long result = -ENOMEM;
  /* Anonymous memory only, as LionsOS mem.c. The hint is ignored without
   * MAP_FIXED, as Linux may. */
  if ((flags & MAP_ANONYMOUS) != 0) {
    const bool none = prot == PROT_NONE;
    const runtime_arena_step step =
        fixed ? runtime_arena_map_fixed(&arena, hint, len, none)
              : runtime_arena_map(&arena, len, none);
    if (step.result == runtime_arena_ok) {
      zero(&step);
      result = (long)step.addr;
    } else {
      result = errno_of(runtime_mem_mmap, step.result);
    }
  }
  /* A refused request can exceed the arena, so the length saturates. */
  const uint64_t traced_len = len > UINT32_MAX ? UINT32_MAX : len;
  const uint64_t packed = traced_len | ((uint64_t)(uint32_t)flags << 32);
  observe(&(runtime_mem_event){.call = runtime_mem_mmap,
                               .fixed = fixed,
                               .addr = hint,
                               .len = len,
                               .result = result},
          (int64_t)packed);
  return result;
}

long runtime_sys_mem_munmap(va_list ap) {
  const uint64_t addr = (uint64_t)va_arg(ap, long);
  const uint64_t len = runtime_sys_arg_size(va_arg(ap, long));
  const runtime_arena_step step = runtime_arena_unmap(&arena, addr, len);
  const long result = errno_of(runtime_mem_munmap, step.result);
  observe(&(runtime_mem_event){.call = runtime_mem_munmap,
                               .addr = addr,
                               .len = len,
                               .result = result},
          (int64_t)len);
  return result;
}

long runtime_sys_mem_mprotect(va_list ap) {
  const uint64_t addr = (uint64_t)va_arg(ap, long);
  const uint64_t len = runtime_sys_arg_size(va_arg(ap, long));
  const int prot = runtime_sys_arg_int(va_arg(ap, long));
  const bool none = prot == PROT_NONE;
  runtime_arena_step step = runtime_arena_protect(&arena, addr, len, none);
  /* Each call commits one PROT_NONE run. The arena validated the whole range
   * first, so the rest cannot be refused, and each run strictly advances. */
  uint64_t end = 0;
  const bool has_end = !ckd_add(&end, addr, len);
  while (step.result == runtime_arena_ok) {
    zero(&step);
    if (step.resume == 0 || !has_end || step.resume >= end) {
      break;
    }
    step = runtime_arena_protect(&arena, step.resume, end - step.resume, none);
  }
  const long result = errno_of(runtime_mem_mprotect, step.result);
  observe(&(runtime_mem_event){.call = runtime_mem_mprotect,
                               .addr = addr,
                               .len = len,
                               .result = result},
          (int64_t)len);
  return result;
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
  const runtime_arena_view view = runtime_arena_observe(&arena);
  runtime_mem_stats_encode(&mem_stats, (uint64_t)beam_heap_start,
                           BEAM_HEAP_SIZE, beam_restart_generation(), &view,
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
