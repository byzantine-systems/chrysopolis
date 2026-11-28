#ifndef CHRYSOPOLIS_RUNTIME_MEM_STATS_H
#define CHRYSOPOLIS_RUNTIME_MEM_STATS_H 1

#include "runtime_arena.h"

#include <chrysopolis/beam_memory.h>

#include <stdbool.h>
#include <stdint.h>

/*
 * Counters over the arena's memory syscalls (brk, mmap, munmap, mprotect),
 * kept to measure churn before deciding whether the arena needs a recycler.
 * Pure: the caller owns the state and describes each call as an event, with
 * the result the libc handler returned. Observing never changes that result.
 * A zero-initialised state is empty.
 *
 * A result in [-4095, -1] is a negative errno, as in the Linux syscall ABI,
 * and the call is refused. Any other value is a result, so an address is
 * never read as an error by its sign. brk follows Linux and reports failure
 * by returning the current break: a brk asking for a nonzero break and
 * getting another one is refused, and brk(0) is a query.
 *
 * A MAP_FIXED mmap is relocated when it succeeds at an address other than
 * the one asked for. The pinned LionsOS mmap ignores the address, so this
 * counts the requests it did not honour, and relocated_pages the pages they
 * consumed.
 *
 * Lengths also count in pages of the caller's page size, rounded up.
 * map_start is the top before the first successful mmap (its address plus
 * its pages). Under a bump allocator every mapping lowers the top by exactly
 * its pages, so map_start - map_low == mapped_pages * page_size. A recycler
 * breaks that equality on purpose.
 *
 * Every counter saturates at UINT64_MAX instead of wrapping. Until it
 * saturates, seq rises by exactly one per observed event, so a reader
 * comparing two snapshots knows how many calls happened in between.
 *
 * enomem_refused counts mmap refusals with ENOMEM, whenever they happened, so
 * runtime_mem_saw_enomem stays true after a later refusal of another kind.
 * Non-law: LionsOS refuses a file-backed mmap with ENOMEM too, which also
 * counts. ERTS maps only anonymous memory here.
 *
 * A page_size of 0 counts no pages (unsigned / and % need a nonzero divisor),
 * so mapped_pages, relocated_pages and the page part of map_start stay 0.
 *
 * O(1). An event whose call is runtime_mem_call_count or above leaves the
 * state unchanged. Unchecked errors: a null stats, event or out.
 *
 * runtime_mem_stats_encode writes the generated ArenaStatus record that
 * /dev/chrysomem serves, with the arena's own view (runtime_arena.h) copied
 * into map_top, live_pages, hole_pages, none_pages and zeroed_pages. Every
 * state encodes to a record its checker accepts. last_refused_call is none
 * until the first refusal, which relies on refused saturating rather than
 * wrapping back to 0.
 */

/* ENOMEM as the Linux AArch64 syscall ABI and musl number it. Pure units do
 * not include <errno.h>, and the adapter static_asserts the two agree. */
static constexpr uint32_t runtime_mem_enomem = 12;

typedef enum : uint8_t {
  runtime_mem_brk,
  runtime_mem_mmap,
  runtime_mem_munmap,
  runtime_mem_mprotect,
  runtime_mem_call_count,
} runtime_mem_call;

typedef struct {
  runtime_mem_call call;
  /* MAP_FIXED, for mmap only. */
  bool fixed;
  /* The requested break for brk, the hint for mmap, the range start for
   * munmap and mprotect. */
  uint64_t addr;
  uint64_t len;
  long result;
} runtime_mem_event;

typedef struct {
  uint64_t seq;
  uint64_t calls[runtime_mem_call_count];
  uint64_t refused;
  uint64_t enomem_refused;
  uint64_t fixed;
  uint64_t fixed_relocated;
  /* Lengths of successful mmap and munmap calls, as requested. */
  uint64_t mapped_bytes;
  uint64_t unmapped_bytes;
  /* Highest break returned, and lowest address a successful mmap returned
   * (0 until the first; the arena never starts at 0). */
  uint64_t brk_high;
  uint64_t map_low;
  /* Page-rounded counterparts, and the top before the first mapping. */
  uint64_t mapped_pages;
  uint64_t relocated_pages;
  uint64_t map_start;
  /* The most recent refused call: its errno (positive, 0 if none, and 0 for
   * a refused brk, which has no errno), its call and its length. */
  uint32_t last_refused_errno;
  runtime_mem_call last_refused_call;
  uint64_t last_refused_len;
} runtime_mem_stats;

[[__nodiscard__]] bool runtime_mem_is_errno(long result);

/* True once any mmap was refused with ENOMEM in this incarnation. */
[[__nodiscard__]] bool runtime_mem_saw_enomem(const runtime_mem_stats *stats);

void runtime_mem_stats_observe(runtime_mem_stats *stats,
                               const runtime_mem_event *event,
                               uint64_t page_size);

void runtime_mem_stats_encode(const runtime_mem_stats *stats,
                              uint64_t arena_base, uint64_t arena_size,
                              uint64_t incarnation,
                              const runtime_arena_view *view,
                              chryso_arena_status *out);

#endif
