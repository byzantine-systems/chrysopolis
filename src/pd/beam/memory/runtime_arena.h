#ifndef CHRYSOPOLIS_RUNTIME_ARENA_H
#define CHRYSOPOLIS_RUNTIME_ARENA_H 1

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * beam_server's arena: the decisions behind brk, mmap, munmap and mprotect
 * over the beam_heap region, replacing LionsOS mem.c's bump allocator.
 * Pure: the caller owns the state and the two page bitmaps, and does every
 * memory write. The unit never touches the arena's bytes, it says which ones
 * the caller must zero.
 *
 * Layout. Pages [0, pages) cover [base, base + size). The break grows up from
 * base. map_top is the lowest mapped page (pages while nothing is mapped).
 * Mappings never sit below the break's page, and the break never passes
 * map_top. Free pages above map_top are holes.
 *
 * State per page: free, mapped, or mapped PROT_NONE. Nothing else. There is
 * no capacity limit: ERTS and musl ignore a failed munmap, so a refusal for
 * lack of bookkeeping space would only leak.
 *
 * Laws (tests/host/beam/memory/suite_arena.c):
 * - every result and page vector equals a page-array model's
 * - a result other than ok changes nothing
 * - map takes the highest free run of its pages above the break, so with no
 *   unmap and no MAP_FIXED the addresses are a top-down bump allocator's
 * - map_fixed returns its address or fails, it never relocates
 * - a page handed out readable, or committed from PROT_NONE, is reported for
 *   zeroing, and a PROT_NONE page is not
 * - freeing the page at map_top raises map_top to the next mapped page
 * - runtime_arena_check holds after every step
 * Non-laws: a double free, or a free of pages never mapped, is ignored as
 * POSIX allows (counted in unmapped_unknown, never an error). The placement
 * is not fragmentation-optimal for mixed sizes.
 *
 * Built with CHRYSO_ARENA_BUMP (the negative-control image only), map never
 * uses a hole and unmap never raises map_top, so freed pages are never
 * reused. Zero-fill and honest MAP_FIXED stay.
 *
 * Ownership: the caller owns the runtime_arena and both bitmaps, which must
 * outlive it, hold `words` words each and not overlap. The struct is
 * transparent only so the adapter can hold it in .bss without allocating:
 * callers write no field and read state through runtime_arena_observe and
 * the page accessors. Not thread-safe. beam_server calls it from one
 * cothread step at a time.
 *
 * Addresses and page counts are uint64_t, not size_t: they come from the
 * 64-bit syscall arguments and go into the ArenaStatus wire record.
 *
 * Every operation is O(words + pages asked for). Checked errors are the
 * results below. Unchecked errors: null pointers, overlapping bitmaps, and
 * state not made by runtime_arena_init or written by the caller.
 */

typedef enum : uint8_t {
  runtime_arena_ok,
  runtime_arena_zero_length,
  runtime_arena_not_aligned,
  /* The range leaves the arena, or its end wraps. */
  runtime_arena_outside,
  runtime_arena_overlaps_brk,
  runtime_arena_not_mapped,
  runtime_arena_exhausted,
} runtime_arena_result;

typedef struct {
  uint64_t base;
  uint64_t size;
  uint64_t page;
  uint64_t pages;
  uint64_t *mapped;
  uint64_t *none;
  size_t words;
  uint64_t brk;
  uint64_t top_page;
  uint64_t live;
  uint64_t none_live;
  uint64_t zeroed;
  uint64_t unmapped_unknown;
} runtime_arena;

/* One step's outcome. addr is the mapping or the break. The caller zeroes
 * [zero_from, zero_from + zero_len) before handing the memory out. resume is
 * nonzero only after a protect that stopped at a run it reported: call
 * protect again from resume to the original end. */
typedef struct {
  runtime_arena_result result;
  uint64_t addr;
  uint64_t zero_from;
  uint64_t zero_len;
  uint64_t resume;
} runtime_arena_step;

typedef struct {
  uint64_t map_top;
  uint64_t live_pages;
  uint64_t hole_pages;
  uint64_t none_pages;
  uint64_t zeroed_pages;
} runtime_arena_view;

typedef enum : uint8_t {
  runtime_arena_check_ok,
  runtime_arena_check_live,
  runtime_arena_check_none,
  runtime_arena_check_none_unmapped,
  runtime_arena_check_tail,
  runtime_arena_check_top,
  runtime_arena_check_brk,
} runtime_arena_check_result;

/* page must be a nonzero power of two, base nonzero and base and size
 * multiples of page, base + size must not wrap, and words * 64 must be at
 * least size / page. Otherwise not_aligned or outside, with *a untouched.
 * Clears both bitmaps. The break starts at base. A nonzero base keeps 0 free
 * as runtime_arena_step.resume's "done". */
[[__nodiscard__]] runtime_arena_result
runtime_arena_init(runtime_arena *a, uint64_t base, uint64_t size,
                   uint64_t page, uint64_t *mapped, uint64_t *none,
                   size_t words);

/* Anonymous mmap without MAP_FIXED. The hint is ignored. */
[[__nodiscard__]] runtime_arena_step
runtime_arena_map(runtime_arena *a, uint64_t len, bool prot_none);

/* MAP_FIXED: claims free pages and replaces mapped ones in [addr, addr+len). */
[[__nodiscard__]] runtime_arena_step runtime_arena_map_fixed(runtime_arena *a,
                                                             uint64_t addr,
                                                             uint64_t len,
                                                             bool prot_none);

[[__nodiscard__]] runtime_arena_step
runtime_arena_unmap(runtime_arena *a, uint64_t addr, uint64_t len);

/* not_mapped unless every page in the range is mapped. A zero length is ok. */
[[__nodiscard__]] runtime_arena_step runtime_arena_protect(runtime_arena *a,
                                                           uint64_t addr,
                                                           uint64_t len,
                                                           bool prot_none);

/* Linux shape: 0 queries. addr is the new break on success and the current
 * one on refusal (exhausted when it would pass map_top, outside below base). */
[[__nodiscard__]] runtime_arena_step runtime_arena_brk(runtime_arena *a,
                                                       uint64_t request);

[[__nodiscard__]] runtime_arena_view
runtime_arena_observe(const runtime_arena *a);

[[__nodiscard__]] runtime_arena_check_result
runtime_arena_check(const runtime_arena *a);

/* For tests: whether page p is mapped, and mapped PROT_NONE. */
[[__nodiscard__]] bool runtime_arena_page_mapped(const runtime_arena *a,
                                                 uint64_t p);
[[__nodiscard__]] bool runtime_arena_page_none(const runtime_arena *a,
                                               uint64_t p);

#endif
