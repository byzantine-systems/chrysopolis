/*
 * The arena's decisions (runtime_arena.h). Two bitmaps, one bit per page:
 * `mapped`, and `none` for mapped PROT_NONE pages, so none is always a subset
 * of mapped. Bits at or past `pages` stay zero, which keeps whole-word counts
 * exact. Every shift count is below 64.
 *
 * Every operation validates its whole range first and changes state only
 * after the last check, so a refusal leaves the arena exactly as it was.
 */
#include "runtime_arena.h"

#include <stdckdint.h>
#include <string.h>

static constexpr uint64_t word_bits = 64;

/* Only the negative-control image defines it: freed pages are never reused. */
#ifdef CHRYSO_ARENA_BUMP
static constexpr bool bump = true;
#else
static constexpr bool bump = false;
#endif

/* popcount returns an int in [0, 64], so the conversion is exact. */
static uint64_t ones(uint64_t word) {
  return (uint64_t)__builtin_popcountll(word);
}

static bool bit_get(const uint64_t *w, uint64_t p) {
  return ((w[p / word_bits] >> (p % word_bits)) & 1u) != 0;
}

/* Mask of the bits [first, end) inside one word, first < end <= first's word
 * end. Shifts stay below 64. */
static uint64_t word_mask(uint64_t first, uint64_t end) {
  const uint64_t lo = UINT64_MAX << (first % word_bits);
  const uint64_t hi = UINT64_MAX >> (word_bits - 1 - (end - 1) % word_bits);
  return lo & hi;
}

static void range_set(uint64_t *w, uint64_t first, uint64_t end) {
  if (first >= end) {
    return;
  }
  const uint64_t fw = first / word_bits;
  const uint64_t lw = (end - 1) / word_bits;
  if (fw == lw) {
    w[fw] |= word_mask(first, end);
    return;
  }
  w[fw] |= UINT64_MAX << (first % word_bits);
  for (uint64_t i = fw + 1; i < lw; i++) {
    w[i] = UINT64_MAX;
  }
  w[lw] |= UINT64_MAX >> (word_bits - 1 - (end - 1) % word_bits);
}

static void range_clear(uint64_t *w, uint64_t first, uint64_t end) {
  if (first >= end) {
    return;
  }
  const uint64_t fw = first / word_bits;
  const uint64_t lw = (end - 1) / word_bits;
  if (fw == lw) {
    w[fw] &= ~word_mask(first, end);
    return;
  }
  w[fw] &= ~(UINT64_MAX << (first % word_bits));
  for (uint64_t i = fw + 1; i < lw; i++) {
    w[i] = 0;
  }
  w[lw] &= ~(UINT64_MAX >> (word_bits - 1 - (end - 1) % word_bits));
}

static uint64_t range_count(const uint64_t *w, uint64_t first, uint64_t end) {
  if (first >= end) {
    return 0;
  }
  const uint64_t fw = first / word_bits;
  const uint64_t lw = (end - 1) / word_bits;
  if (fw == lw) {
    return ones(w[fw] & word_mask(first, end));
  }
  uint64_t n = ones(w[fw] & (UINT64_MAX << (first % word_bits)));
  for (uint64_t i = fw + 1; i < lw; i++) {
    n += ones(w[i]);
  }
  n += ones(w[lw] & (UINT64_MAX >> (word_bits - 1 - (end - 1) % word_bits)));
  return n;
}

/* The first set bit at or after `from`, or `pages` when there is none. */
static uint64_t next_set(const uint64_t *w, uint64_t from, uint64_t pages) {
  if (from >= pages) {
    return pages;
  }
  uint64_t i = from / word_bits;
  uint64_t word = w[i] & (UINT64_MAX << (from % word_bits));
  const uint64_t last = (pages - 1) / word_bits;
  while (word == 0) {
    if (i == last) {
      return pages;
    }
    word = w[++i];
  }
  /* word is nonzero, so ctz is defined and in [0, 63]. */
  const uint64_t p = i * word_bits + (uint64_t)__builtin_ctzll(word);
  return p < pages ? p : pages;
}

static uint64_t saturating_add(uint64_t a, uint64_t b) {
  uint64_t sum = 0;
  return ckd_add(&sum, a, b) ? UINT64_MAX : sum;
}

/* The page the break has reached, rounded up: mappings start at or above it. */
static uint64_t brk_page(const runtime_arena *a) {
  return (a->brk - a->base + a->page - 1) / a->page;
}

static runtime_arena_step refused(runtime_arena_result r) {
  return (runtime_arena_step){.result = r};
}

typedef struct {
  runtime_arena_result result;
  uint64_t first;
  uint64_t end;
} page_range;

/* [addr, addr + len) as pages, len rounded up as Linux does. */
static page_range range_of(const runtime_arena *a, uint64_t addr,
                           uint64_t len) {
  if (len == 0) {
    return (page_range){.result = runtime_arena_zero_length};
  }
  if (addr % a->page != 0) {
    return (page_range){.result = runtime_arena_not_aligned};
  }
  uint64_t padded = 0;
  uint64_t end = 0;
  if (addr < a->base || ckd_add(&padded, len, a->page - 1) ||
      ckd_add(&end, addr, padded & ~(a->page - 1)) || end > a->base + a->size) {
    return (page_range){.result = runtime_arena_outside};
  }
  return (page_range){.result = runtime_arena_ok,
                      .first = (addr - a->base) / a->page,
                      .end = (end - a->base) / a->page};
}

/* The highest run of n free pages at or above lo. Scanning down from the top,
 * whole free or whole full words are taken 64 pages at a time. */
static bool highest_run(const runtime_arena *a, uint64_t n, uint64_t lo,
                        uint64_t *start) {
  uint64_t run = 0;
  uint64_t p = a->pages;
  while (p > lo) {
    if (p % word_bits == 0 && p - lo >= word_bits) {
      const uint64_t word = a->mapped[p / word_bits - 1];
      if (word == 0) {
        run += word_bits;
        p -= word_bits;
        if (run >= n) {
          *start = p + (run - n);
          return true;
        }
        continue;
      }
      if (word == UINT64_MAX) {
        run = 0;
        p -= word_bits;
        continue;
      }
    }
    p--;
    if (bit_get(a->mapped, p)) {
      run = 0;
    } else if (++run >= n) {
      *start = p;
      return true;
    }
  }
  return false;
}

runtime_arena_result runtime_arena_init(runtime_arena *a, uint64_t base,
                                        uint64_t size, uint64_t page,
                                        uint64_t *mapped, uint64_t *none,
                                        size_t words) {
  if (page == 0 || (page & (page - 1)) != 0 || base % page != 0 ||
      size % page != 0) {
    return runtime_arena_not_aligned;
  }
  uint64_t top = 0;
  size_t bytes = 0;
  if (base == 0 || ckd_add(&top, base, size) ||
      ckd_mul(&bytes, words, sizeof(uint64_t))) {
    return runtime_arena_outside;
  }
  const uint64_t pages = size / page;
  uint64_t capacity = 0;
  if (!ckd_mul(&capacity, (uint64_t)words, word_bits) && capacity < pages) {
    return runtime_arena_outside;
  }
  memset(mapped, 0, bytes);
  memset(none, 0, bytes);
  *a = (runtime_arena){.base = base,
                       .size = size,
                       .page = page,
                       .pages = pages,
                       .mapped = mapped,
                       .none = none,
                       .words = words,
                       .brk = base,
                       .top_page = pages};
  return runtime_arena_ok;
}

runtime_arena_step runtime_arena_map(runtime_arena *a, uint64_t len,
                                     bool prot_none) {
  if (len == 0) {
    return refused(runtime_arena_zero_length);
  }
  uint64_t padded = 0;
  if (ckd_add(&padded, len, a->page - 1)) {
    return refused(runtime_arena_exhausted);
  }
  const uint64_t n = padded / a->page;
  const uint64_t lo = brk_page(a);
  uint64_t start = 0;
  if (bump) {
    if (n > a->top_page - lo) {
      return refused(runtime_arena_exhausted);
    }
    start = a->top_page - n;
  } else if (n > a->pages || !highest_run(a, n, lo, &start)) {
    return refused(runtime_arena_exhausted);
  }
  range_set(a->mapped, start, start + n);
  a->live += n;
  if (start < a->top_page) {
    a->top_page = start;
  }
  const uint64_t addr = a->base + start * a->page;
  if (prot_none) {
    range_set(a->none, start, start + n);
    a->none_live += n;
    return (runtime_arena_step){.result = runtime_arena_ok, .addr = addr};
  }
  a->zeroed = saturating_add(a->zeroed, n);
  return (runtime_arena_step){.result = runtime_arena_ok,
                              .addr = addr,
                              .zero_from = addr,
                              .zero_len = n * a->page};
}

runtime_arena_step runtime_arena_map_fixed(runtime_arena *a, uint64_t addr,
                                           uint64_t len, bool prot_none) {
  const page_range r = range_of(a, addr, len);
  if (r.result != runtime_arena_ok) {
    return refused(r.result);
  }
  if (r.first < brk_page(a)) {
    return refused(runtime_arena_overlaps_brk);
  }
  const uint64_t n = r.end - r.first;
  a->live += n - range_count(a->mapped, r.first, r.end);
  const uint64_t none_before = range_count(a->none, r.first, r.end);
  range_set(a->mapped, r.first, r.end);
  if (r.first < a->top_page) {
    a->top_page = r.first;
  }
  if (prot_none) {
    range_set(a->none, r.first, r.end);
    a->none_live += n - none_before;
    return (runtime_arena_step){.result = runtime_arena_ok, .addr = addr};
  }
  range_clear(a->none, r.first, r.end);
  a->none_live -= none_before;
  a->zeroed = saturating_add(a->zeroed, n);
  return (runtime_arena_step){.result = runtime_arena_ok,
                              .addr = addr,
                              .zero_from = addr,
                              .zero_len = n * a->page};
}

runtime_arena_step runtime_arena_unmap(runtime_arena *a, uint64_t addr,
                                       uint64_t len) {
  const page_range r = range_of(a, addr, len);
  if (r.result != runtime_arena_ok) {
    return refused(r.result);
  }
  if (r.first < brk_page(a)) {
    return refused(runtime_arena_overlaps_brk);
  }
  const uint64_t freed = range_count(a->mapped, r.first, r.end);
  a->unmapped_unknown =
      saturating_add(a->unmapped_unknown, (r.end - r.first) - freed);
  a->live -= freed;
  a->none_live -= range_count(a->none, r.first, r.end);
  range_clear(a->mapped, r.first, r.end);
  range_clear(a->none, r.first, r.end);
  /* The pull-back: the gap below the lowest mapping grows back, so brk and
   * later mappings can use it. The bump control never reclaims. */
  if (!bump && a->top_page < a->pages && !bit_get(a->mapped, a->top_page)) {
    a->top_page = next_set(a->mapped, a->top_page, a->pages);
  }
  return (runtime_arena_step){.result = runtime_arena_ok, .addr = addr};
}

runtime_arena_step runtime_arena_protect(runtime_arena *a, uint64_t addr,
                                         uint64_t len, bool prot_none) {
  if (addr % a->page != 0) {
    return refused(runtime_arena_not_aligned);
  }
  if (len == 0) {
    return (runtime_arena_step){.result = runtime_arena_ok, .addr = addr};
  }
  const page_range r = range_of(a, addr, len);
  if (r.result != runtime_arena_ok) {
    return refused(r.result);
  }
  if (range_count(a->mapped, r.first, r.end) != r.end - r.first) {
    return refused(runtime_arena_not_mapped);
  }
  if (prot_none) {
    a->none_live += (r.end - r.first) - range_count(a->none, r.first, r.end);
    range_set(a->none, r.first, r.end);
    return (runtime_arena_step){.result = runtime_arena_ok, .addr = addr};
  }
  /* Commit the first PROT_NONE run in the range and report it for zeroing.
   * Pages already readable keep their bytes. */
  const uint64_t q = next_set(a->none, r.first, r.end);
  if (q >= r.end) {
    return (runtime_arena_step){.result = runtime_arena_ok, .addr = addr};
  }
  uint64_t e = q;
  while (e < r.end && bit_get(a->none, e)) {
    e++;
  }
  range_clear(a->none, q, e);
  a->none_live -= e - q;
  a->zeroed = saturating_add(a->zeroed, e - q);
  const bool more = next_set(a->none, e, r.end) < r.end;
  return (runtime_arena_step){.result = runtime_arena_ok,
                              .addr = addr,
                              .zero_from = a->base + q * a->page,
                              .zero_len = (e - q) * a->page,
                              .resume = more ? a->base + e * a->page : 0};
}

runtime_arena_step runtime_arena_brk(runtime_arena *a, uint64_t request) {
  if (request == 0) {
    return (runtime_arena_step){.result = runtime_arena_ok, .addr = a->brk};
  }
  if (request < a->base) {
    return (runtime_arena_step){.result = runtime_arena_outside,
                                .addr = a->brk};
  }
  if (request > a->base + a->top_page * a->page) {
    return (runtime_arena_step){.result = runtime_arena_exhausted,
                                .addr = a->brk};
  }
  a->brk = request;
  return (runtime_arena_step){.result = runtime_arena_ok, .addr = a->brk};
}

runtime_arena_view runtime_arena_observe(const runtime_arena *a) {
  /* Holes come from the bitmap, live from the counter, so live + holes equals
   * the span above map_top only while the counter agrees with the bits. */
  const uint64_t span = a->pages - a->top_page;
  return (runtime_arena_view){
      .map_top = a->base + a->top_page * a->page,
      .live_pages = a->live,
      .hole_pages = span - range_count(a->mapped, a->top_page, a->pages),
      .none_pages = a->none_live,
      .zeroed_pages = a->zeroed,
  };
}

runtime_arena_check_result runtime_arena_check(const runtime_arena *a) {
  /* init proved words * 64 >= pages, or that the product does not fit, in
   * which case the last bit worth checking is the last page's word. */
  uint64_t capacity = 0;
  if (ckd_mul(&capacity, (uint64_t)a->words, word_bits)) {
    capacity = (a->pages + word_bits - 1) / word_bits * word_bits;
  }
  if (range_count(a->mapped, a->pages, capacity) != 0 ||
      range_count(a->none, a->pages, capacity) != 0) {
    return runtime_arena_check_tail;
  }
  if (range_count(a->mapped, 0, a->pages) != a->live) {
    return runtime_arena_check_live;
  }
  if (range_count(a->none, 0, a->pages) != a->none_live) {
    return runtime_arena_check_none;
  }
  for (size_t i = 0; i < a->words; i++) {
    if ((a->none[i] & ~a->mapped[i]) != 0) {
      return runtime_arena_check_none_unmapped;
    }
  }
  const uint64_t lowest = next_set(a->mapped, 0, a->pages);
  if (a->top_page > a->pages ||
      (bump ? a->top_page > lowest : a->top_page != lowest)) {
    return runtime_arena_check_top;
  }
  if (a->brk < a->base || a->brk > a->base + a->top_page * a->page) {
    return runtime_arena_check_brk;
  }
  return runtime_arena_check_ok;
}

bool runtime_arena_page_mapped(const runtime_arena *a, uint64_t p) {
  return p < a->pages && bit_get(a->mapped, p);
}

bool runtime_arena_page_none(const runtime_arena *a, uint64_t p) {
  return p < a->pages && bit_get(a->none, p);
}
