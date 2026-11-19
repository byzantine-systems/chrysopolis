#include "runtime_mem_stats.h"

#include <stdckdint.h>
#include <string.h>

static constexpr long max_errno = 4095;

bool runtime_mem_saw_enomem(const runtime_mem_stats *stats) {
  return stats->enomem_refused != 0;
}

bool runtime_mem_is_errno(long result) {
  return result < 0 && result >= -max_errno;
}

static uint64_t saturating_add(uint64_t a, uint64_t b) {
  uint64_t sum = 0;
  return ckd_add(&sum, a, b) ? UINT64_MAX : sum;
}

static uint64_t saturating_mul(uint64_t a, uint64_t b) {
  uint64_t product = 0;
  return ckd_mul(&product, a, b) ? UINT64_MAX : product;
}

static void bump(uint64_t *counter) { *counter = saturating_add(*counter, 1); }

/* Pages a length occupies once rounded up. Division and remainder cannot
 * overflow, so the round-up needs no checked add. A zero page size counts no
 * pages, since unsigned / and % need a nonzero divisor. */
static uint64_t pages_of(uint64_t len, uint64_t page_size) {
  if (page_size == 0) {
    return 0;
  }
  return len / page_size + (len % page_size != 0 ? 1 : 0);
}

static bool refused(const runtime_mem_event *event) {
  if (runtime_mem_is_errno(event->result)) {
    return true;
  }
  return event->call == runtime_mem_brk && event->addr != 0 &&
         (uint64_t)event->result != event->addr;
}

static void record_refusal(runtime_mem_stats *stats,
                           const runtime_mem_event *event) {
  bump(&stats->refused);
  if (event->call == runtime_mem_mmap &&
      event->result == -(long)runtime_mem_enomem) {
    bump(&stats->enomem_refused);
  }
  stats->last_refused_errno =
      runtime_mem_is_errno(event->result) ? (uint32_t)-event->result : 0;
  stats->last_refused_call = event->call;
  stats->last_refused_len = event->len;
}

void runtime_mem_stats_observe(runtime_mem_stats *stats,
                               const runtime_mem_event *event,
                               uint64_t page_size) {
  if (event->call >= runtime_mem_call_count) {
    return;
  }
  bump(&stats->seq);
  bump(&stats->calls[event->call]);
  if (event->call == runtime_mem_mmap && event->fixed) {
    bump(&stats->fixed);
  }
  if (refused(event)) {
    record_refusal(stats, event);
    return;
  }

  const uint64_t value = (uint64_t)event->result;
  switch (event->call) {
  case runtime_mem_brk:
    if (value > stats->brk_high) {
      stats->brk_high = value;
    }
    return;
  case runtime_mem_mmap: {
    const uint64_t pages = pages_of(event->len, page_size);
    if (event->fixed && value != event->addr) {
      bump(&stats->fixed_relocated);
      stats->relocated_pages = saturating_add(stats->relocated_pages, pages);
    }
    stats->mapped_bytes = saturating_add(stats->mapped_bytes, event->len);
    stats->mapped_pages = saturating_add(stats->mapped_pages, pages);
    if (stats->map_low == 0) {
      /* The top before this first mapping, under a bump allocator. */
      stats->map_start =
          saturating_add(value, saturating_mul(pages, page_size));
    }
    if (stats->map_low == 0 || value < stats->map_low) {
      stats->map_low = value;
    }
    return;
  }
  case runtime_mem_munmap:
    stats->unmapped_bytes = saturating_add(stats->unmapped_bytes, event->len);
    return;
  case runtime_mem_mprotect:
    return;
  case runtime_mem_call_count:
    return;
  }
}

static_assert(runtime_mem_call_count ==
              sizeof((chryso_arena_status){}.calls) / sizeof(uint64_t));

static chryso_arena_call wire_call(runtime_mem_call call) {
  switch (call) {
  case runtime_mem_brk:
    return chryso_arena_call_brk;
  case runtime_mem_mmap:
    return chryso_arena_call_mmap;
  case runtime_mem_munmap:
    return chryso_arena_call_munmap;
  case runtime_mem_mprotect:
    return chryso_arena_call_mprotect;
  case runtime_mem_call_count:
    return chryso_arena_call_none;
  }
  /* Reachable: the enum object can hold any uint8_t, and the mapping is
   * total. Not unreachable(). */
  return chryso_arena_call_none;
}

void runtime_mem_stats_encode(const runtime_mem_stats *stats,
                              uint64_t arena_base, uint64_t arena_size,
                              uint64_t incarnation,
                              const runtime_arena_view *view,
                              chryso_arena_status *out) {
  /* Written in place: no 256-byte temporary on the caller's cothread stack.
   * The record has no padding (the generated header pins every offset), so
   * the memset leaves every byte the members do not set, the reserved ones
   * included, at zero. */
  memset(out, 0, sizeof *out);
  out->magic = chryso_magic_arena;
  out->version = chryso_abi_version;
  if (stats->refused != 0) {
    out->last_refused_call = wire_call(stats->last_refused_call);
    out->last_refused_errno = stats->last_refused_errno;
    out->last_refused_len = stats->last_refused_len;
  }
  out->seq = stats->seq;
  out->arena_base = arena_base;
  out->arena_size = arena_size;
  for (size_t i = 0; i < runtime_mem_call_count; i++) {
    out->calls[i] = stats->calls[i];
  }
  out->refused = stats->refused;
  out->fixed = stats->fixed;
  out->fixed_relocated = stats->fixed_relocated;
  out->mapped_bytes = stats->mapped_bytes;
  out->unmapped_bytes = stats->unmapped_bytes;
  out->brk_high = stats->brk_high;
  out->map_low = stats->map_low;
  out->mapped_pages = stats->mapped_pages;
  out->incarnation = incarnation;
  out->relocated_pages = stats->relocated_pages;
  out->map_start = stats->map_start;
  out->map_top = view->map_top;
  out->live_pages = view->live_pages;
  out->hole_pages = view->hole_pages;
  out->none_pages = view->none_pages;
  out->zeroed_pages = view->zeroed_pages;
}
