/* runtime_mem_stats.h: boundary rows, then random event sequences against a
 * reference model. The observation is the whole runtime_mem_stats value.
 *
 * Laws:
 * - model: after every event the state equals the model's;
 * - seq counts valid events until it saturates, and the per-call counts sum
 *   to it;
 * - an invalid call leaves the state unchanged;
 * - only [-4095, -1] is an errno, so an address above LONG_MAX is a result;
 * - every counter saturates rather than wraps;
 * - brk_high never falls, map_low never rises once set, and
 *   fixed_relocated never exceeds fixed;
 * - encode: every reached state encodes, over a poisoned buffer, to a record
 *   its generated checker accepts, with zero reserved bytes, every counter
 *   copied, and last_refused_call none exactly while nothing was refused;
 * - conservation: under a bump allocator map_start - map_low equals
 *   mapped_pages * page, and a reusing allocator breaks it.
 *
 * Planted defects (each run on a copy of the tree):
 * | Defect | Caught by |
 * |---|---|
 * | enomem kept only from the last refusal | enomem_sticky, model |
 * | encode skips the memset | encode_rows, model |
 * | encode maps calls one off | encode_rows, model |
 * | encode drops one counter (map_low) | model |
 * | encode keeps the last refusal while none happened | encode_rows, model |
 * | any negative result is an errno | errno_range, model |
 * | brk(0) counted as refused | brk_rows, model |
 * | fixed_relocated counted for a refused MAP_FIXED | fixed_rows, model |
 * | saturating_add wraps | saturation |
 * | an invalid call bumps seq | invalid_call |
 * | a refused zero-length mmap leaves no trace | refusal_rows |
 * | pages rounded down | page_rows, conservation, model |
 * | map_start taken from the latest mapping | page_rows, conservation, model |
 * | relocated_pages counted for an honoured MAP_FIXED | page_rows, model |
 */
#include "check.h"
#include "prop.h"

#include "runtime_mem_stats.h"

#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static constexpr size_t rounds = 400;
static constexpr size_t max_events = 64;
static constexpr uint64_t page = 4096;

static runtime_mem_event ev(runtime_mem_call call, uint64_t addr, uint64_t len,
                            long result) {
  return (runtime_mem_event){
      .call = call, .addr = addr, .len = len, .result = result};
}

static runtime_mem_stats after(runtime_mem_stats s, runtime_mem_event e) {
  runtime_mem_stats_observe(&s, &e, page);
  return s;
}

/* Member by member: struct padding is unspecified after a copy, so memcmp
 * over the whole object could fail on bytes no member owns. */
static bool same(const runtime_mem_stats *a, const runtime_mem_stats *b) {
  for (size_t c = 0; c < runtime_mem_call_count; c++) {
    if (a->calls[c] != b->calls[c]) {
      return false;
    }
  }
  return a->seq == b->seq && a->refused == b->refused &&
         a->enomem_refused == b->enomem_refused && a->fixed == b->fixed &&
         a->fixed_relocated == b->fixed_relocated &&
         a->mapped_bytes == b->mapped_bytes &&
         a->unmapped_bytes == b->unmapped_bytes && a->brk_high == b->brk_high &&
         a->map_low == b->map_low && a->mapped_pages == b->mapped_pages &&
         a->relocated_pages == b->relocated_pages &&
         a->map_start == b->map_start &&
         a->last_refused_errno == b->last_refused_errno &&
         a->last_refused_call == b->last_refused_call &&
         a->last_refused_len == b->last_refused_len;
}

static void test_errno_range(void) {
  CHECK(runtime_mem_is_errno(-1));
  CHECK(runtime_mem_is_errno(-4095));
  CHECK(!runtime_mem_is_errno(-4096));
  CHECK(!runtime_mem_is_errno(0));
  CHECK(!runtime_mem_is_errno(LONG_MIN));
  /* An mmap returning an address with the top bit set is a success. */
  const runtime_mem_stats s =
      after((runtime_mem_stats){}, ev(runtime_mem_mmap, 0, 4096, LONG_MIN));
  CHECK_EQ_U64(s.refused, 0);
  CHECK_EQ_U64(s.map_low, (uint64_t)LONG_MIN);
}

static void test_brk_rows(void) {
  runtime_mem_stats s = {};
  s = after(s, ev(runtime_mem_brk, 0, 0, 0x40000000)); /* query */
  CHECK_EQ_U64(s.refused, 0);
  CHECK_EQ_U64(s.brk_high, 0x40000000);
  s = after(s, ev(runtime_mem_brk, 0x40010000, 0, 0x40010000)); /* grow */
  CHECK_EQ_U64(s.refused, 0);
  CHECK_EQ_U64(s.brk_high, 0x40010000);
  s = after(s, ev(runtime_mem_brk, 0x40008000, 0, 0x40008000)); /* shrink */
  CHECK_EQ_U64(s.brk_high, 0x40010000);
  s = after(s, ev(runtime_mem_brk, 0x7fff0000, 0, 0x40008000)); /* refused */
  CHECK_EQ_U64(s.refused, 1);
  CHECK_EQ_U64(s.last_refused_errno, 0);
  CHECK(s.last_refused_call == runtime_mem_brk);
  CHECK_EQ_U64(s.calls[runtime_mem_brk], 4);
}

static void test_fixed_rows(void) {
  runtime_mem_stats s = {};
  runtime_mem_event honoured =
      ev(runtime_mem_mmap, 0x50000000, 8192, 0x50000000);
  honoured.fixed = true;
  runtime_mem_event moved = ev(runtime_mem_mmap, 0x50000000, 8192, 0x5fffe000);
  moved.fixed = true;
  runtime_mem_event failed = ev(runtime_mem_mmap, 0x50000000, 8192, -12);
  failed.fixed = true;
  s = after(s, honoured);
  s = after(s, moved);
  s = after(s, failed);
  CHECK_EQ_U64(s.fixed, 3);
  CHECK_EQ_U64(s.fixed_relocated, 1);
  CHECK_EQ_U64(s.mapped_bytes, 16384);
  CHECK_EQ_U64(s.map_low, 0x50000000);
  /* A hint without MAP_FIXED is never a relocation. */
  s = after(s, ev(runtime_mem_mmap, 0x50000000, 4096, 0x40000000));
  CHECK_EQ_U64(s.fixed_relocated, 1);
  CHECK_EQ_U64(s.map_low, 0x40000000);
}

static void test_refusal_rows(void) {
  runtime_mem_stats s = {};
  s = after(s, ev(runtime_mem_mmap, 0, 0, -22)); /* EINVAL, zero length */
  CHECK_EQ_U64(s.refused, 1);
  CHECK_EQ_U64(s.last_refused_errno, 22);
  CHECK(s.last_refused_call == runtime_mem_mmap);
  CHECK_EQ_U64(s.last_refused_len, 0);
  CHECK_EQ_U64(s.mapped_bytes, 0);
  CHECK_EQ_U64(s.map_low, 0);
  s = after(s, ev(runtime_mem_munmap, 0x40000000, 4096, -22));
  CHECK_EQ_U64(s.unmapped_bytes, 0);
  CHECK(s.last_refused_call == runtime_mem_munmap);
  s = after(s, ev(runtime_mem_munmap, 0x40000000, 4096, 0));
  CHECK_EQ_U64(s.unmapped_bytes, 4096);
  s = after(s, ev(runtime_mem_mprotect, 0x40000000, 4096, 0));
  CHECK_EQ_U64(s.refused, 2);
  CHECK_EQ_U64(s.seq, 4);
}

/* An ENOMEM refusal stays recorded after a later refusal of another
 * kind, so the BEAM's exit is still classified oom. */
static void test_enomem_sticky(void) {
  runtime_mem_stats s = {};
  CHECK(!runtime_mem_saw_enomem(&s));
  s = after(s, ev(runtime_mem_mmap, 0, 1u << 20, -12));
  CHECK(runtime_mem_saw_enomem(&s));
  s = after(s, ev(runtime_mem_brk, 0x7fff0000, 0, 0x40000000));
  s = after(s, ev(runtime_mem_munmap, 0x40000000, 4096, -22));
  CHECK(runtime_mem_saw_enomem(&s));
  CHECK_EQ_U64(s.last_refused_errno, 22);
  /* Only mmap refusals count: a brk has no errno, an EINVAL is not ENOMEM. */
  runtime_mem_stats t = {};
  t = after(t, ev(runtime_mem_mmap, 0, 0, -22));
  t = after(t, ev(runtime_mem_munmap, 0, 4096, -12));
  CHECK(!runtime_mem_saw_enomem(&t));
}

static void test_invalid_call(void) {
  runtime_mem_stats s = {.seq = 7, .refused = 3};
  const runtime_mem_stats before = s;
  runtime_mem_event bad = ev(runtime_mem_mmap, 0, 4096, -12);
  bad.call = runtime_mem_call_count;
  runtime_mem_stats_observe(&s, &bad, page);
  CHECK(same(&s, &before));
  bad.call = (runtime_mem_call)200;
  runtime_mem_stats_observe(&s, &bad, page);
  CHECK(same(&s, &before));
}

static void test_saturation(void) {
  runtime_mem_stats s = {.seq = UINT64_MAX,
                         .refused = UINT64_MAX,
                         .mapped_bytes = UINT64_MAX - 1,
                         .unmapped_bytes = UINT64_MAX};
  s.calls[runtime_mem_mmap] = UINT64_MAX;
  s = after(s, ev(runtime_mem_mmap, 0, 4096, 0x40000000));
  CHECK_EQ_U64(s.seq, UINT64_MAX);
  CHECK_EQ_U64(s.calls[runtime_mem_mmap], UINT64_MAX);
  CHECK_EQ_U64(s.mapped_bytes, UINT64_MAX);
  s = after(s, ev(runtime_mem_mmap, 0, 4096, -12));
  CHECK_EQ_U64(s.refused, UINT64_MAX);
  s = after(s, ev(runtime_mem_munmap, 0, 4096, 0));
  CHECK_EQ_U64(s.unmapped_bytes, UINT64_MAX);
}

/* The reference model, written apart from the unit: a pre-check clamp
 * instead of ckd_add. */
static uint64_t plus(uint64_t a, uint64_t b) {
  return a > UINT64_MAX - b ? UINT64_MAX : a + b;
}

static uint64_t times(uint64_t a, uint64_t b) {
  return a != 0 && b > UINT64_MAX / a ? UINT64_MAX : a * b;
}

/* Rounded-up pages, by a different formula from the unit's. */
static uint64_t model_pages(uint64_t len) {
  return len == 0 ? 0 : (len - 1) / page + 1;
}

static void model_step(runtime_mem_stats *m, const runtime_mem_event *e) {
  if ((unsigned)e->call >= (unsigned)runtime_mem_call_count) {
    return;
  }
  m->seq = plus(m->seq, 1);
  m->calls[e->call] = plus(m->calls[e->call], 1);
  const bool is_errno = e->result >= -4095 && e->result <= -1;
  const bool brk_failed = e->call == runtime_mem_brk && e->addr != 0 &&
                          (uint64_t)e->result != e->addr;
  if (e->call == runtime_mem_mmap && e->fixed) {
    m->fixed = plus(m->fixed, 1);
  }
  if (is_errno || brk_failed) {
    m->refused = plus(m->refused, 1);
    if (e->call == runtime_mem_mmap && e->result == -12) {
      m->enomem_refused = plus(m->enomem_refused, 1);
    }
    m->last_refused_errno = is_errno ? (uint32_t)(-e->result) : 0;
    m->last_refused_call = e->call;
    m->last_refused_len = e->len;
    return;
  }
  const uint64_t v = (uint64_t)e->result;
  if (e->call == runtime_mem_brk && v > m->brk_high) {
    m->brk_high = v;
  }
  if (e->call == runtime_mem_mmap) {
    const uint64_t pages = model_pages(e->len);
    if (e->fixed && v != e->addr) {
      m->fixed_relocated = plus(m->fixed_relocated, 1);
      m->relocated_pages = plus(m->relocated_pages, pages);
    }
    m->mapped_bytes = plus(m->mapped_bytes, e->len);
    m->mapped_pages = plus(m->mapped_pages, pages);
    if (m->map_low == 0) {
      m->map_start = plus(v, times(pages, page));
    }
    if (m->map_low == 0 || v < m->map_low) {
      m->map_low = v;
    }
  }
  if (e->call == runtime_mem_munmap) {
    m->unmapped_bytes = plus(m->unmapped_bytes, e->len);
  }
}

/* Boundary values first, random values sometimes. */
static long draw_result(prop_rng *rng, uint64_t addr) {
  static const long edges[] = {-1, -4095,    -4096,    -12,       -22,
                               0,  LONG_MIN, LONG_MAX, 0x40000000};
  switch (prop_below(rng, 4)) {
  case 0:
    return edges[prop_below(rng, sizeof edges / sizeof edges[0])];
  case 1:
    return (long)addr; /* honoured */
  default:
    return (long)(0x40000000 + (prop_next(rng) & 0x1fffffff));
  }
}

static runtime_mem_event draw_event(prop_rng *rng) {
  static const uint64_t lens[] = {0, 1, 4095, 4096, 4097, UINT64_MAX};
  runtime_mem_event e = {
      .call = (runtime_mem_call)prop_below(rng, runtime_mem_call_count + 1),
      .fixed = prop_chance(rng, 30),
      .addr =
          prop_chance(rng, 20) ? 0 : 0x40000000 + (prop_next(rng) & 0xfff000),
      .len = prop_chance(rng, 50) ? lens[prop_below(rng, 6)]
                                  : prop_below(rng, 1u << 24),
  };
  e.result = draw_result(rng, e.addr);
  return e;
}

static constexpr uint64_t arena_base = 0x40000000;
static constexpr uint64_t arena_size = 0x20000000;
static constexpr uint64_t incarnation = 3;
/* Distinct values, so a field copied into the wrong slot fails. */
static const runtime_arena_view view = {.map_top = 0x5fff0000,
                                        .live_pages = 11,
                                        .hole_pages = 5,
                                        .none_pages = 3,
                                        .zeroed_pages = 7};

static uint16_t wire_call_of(runtime_mem_call call) {
  static const uint16_t wire[runtime_mem_call_count] = {
      [runtime_mem_brk] = chryso_arena_call_brk,
      [runtime_mem_mmap] = chryso_arena_call_mmap,
      [runtime_mem_munmap] = chryso_arena_call_munmap,
      [runtime_mem_mprotect] = chryso_arena_call_mprotect,
  };
  return wire[call];
}

static bool encodes_faithfully(const runtime_mem_stats *s) {
  chryso_arena_status out;
  memset(&out, 0xaa, sizeof out);
  runtime_mem_stats_encode(s, arena_base, arena_size, incarnation, &view, &out);
  uint8_t bytes[sizeof out];
  memcpy(bytes, &out, sizeof out);
  if (chryso_check_arena_status(bytes, sizeof bytes) != chryso_abi_reject_ok) {
    return false;
  }
  for (size_t i = 0; i < sizeof out.reserved; i++) {
    if (out.reserved[i] != 0) {
      return false;
    }
  }
  for (size_t c = 0; c < runtime_mem_call_count; c++) {
    if (out.calls[c] != s->calls[c]) {
      return false;
    }
  }
  const bool any = s->refused != 0;
  return out.magic == chryso_magic_arena && out.version == chryso_abi_version &&
         out.seq == s->seq && out.arena_base == arena_base &&
         out.arena_size == arena_size && out.refused == s->refused &&
         out.fixed == s->fixed && out.fixed_relocated == s->fixed_relocated &&
         out.mapped_bytes == s->mapped_bytes &&
         out.unmapped_bytes == s->unmapped_bytes &&
         out.brk_high == s->brk_high && out.map_low == s->map_low &&
         out.mapped_pages == s->mapped_pages &&
         out.relocated_pages == s->relocated_pages &&
         out.map_start == s->map_start && out.incarnation == incarnation &&
         out.map_top == view.map_top && out.live_pages == view.live_pages &&
         out.hole_pages == view.hole_pages &&
         out.none_pages == view.none_pages &&
         out.zeroed_pages == view.zeroed_pages &&
         out.last_refused_call == (any ? wire_call_of(s->last_refused_call)
                                       : chryso_arena_call_none) &&
         out.last_refused_errno == (any ? s->last_refused_errno : 0) &&
         out.last_refused_len == (any ? s->last_refused_len : 0);
}

/* A bump allocator lowers the top by exactly each mapping's pages, so
 * map_start - map_low == mapped_pages * page, whatever the lengths, the
 * initial gap left by libc_init, or MAP_FIXED requests it relocates. */
static uint64_t bump_trace(prop_rng *rng, runtime_mem_stats *s, bool reuse) {
  uint64_t top = arena_base + arena_size - page * prop_below(rng, 64);
  uint64_t freed = 0;
  const size_t n = 1 + prop_below(rng, 48);
  for (size_t i = 0; i < n; i++) {
    const uint64_t len = 1 + prop_below(rng, 1u << 20);
    top -= model_pages(len) * page;
    uint64_t addr = top;
    if (reuse && freed != 0 && i == n - 1) {
      /* A recycler hands the earlier pages back instead of lowering the top. */
      addr = freed;
      top += model_pages(len) * page;
    }
    if (i == 0) {
      freed = addr;
    }
    runtime_mem_event e = ev(runtime_mem_mmap, addr ^ page, len, (long)addr);
    e.fixed = prop_chance(rng, 20);
    runtime_mem_stats_observe(s, &e, page);
    if (prop_chance(rng, 30)) {
      runtime_mem_stats_observe(s,
                                &(runtime_mem_event){.call = runtime_mem_munmap,
                                                     .addr = addr,
                                                     .len = len,
                                                     .result = 0},
                                page);
    }
  }
  return n;
}

static void test_conservation(void) {
  prop_rng rng = prop_seed(0xa1a1a1);
  for (size_t r = 0; r < rounds; r++) {
    runtime_mem_stats s = {};
    (void)bump_trace(&rng, &s, false);
    CHECK_EQ_U64(s.map_start - s.map_low, s.mapped_pages * page);
  }
  /* A recycler breaks the equality, which is how the bump law tells bump
   * from reuse. */
  size_t broken = 0;
  for (size_t r = 0; r < rounds; r++) {
    runtime_mem_stats s = {};
    if (bump_trace(&rng, &s, true) > 1 &&
        s.map_start - s.map_low != s.mapped_pages * page) {
      broken++;
    }
  }
  CHECK(broken > 0);
}

static void test_page_rows(void) {
  runtime_mem_stats s = {};
  s = after(s, ev(runtime_mem_mmap, 0, 1, 0x5ffff000));
  s = after(s, ev(runtime_mem_mmap, 0, 4096, 0x5fffe000));
  s = after(s, ev(runtime_mem_mmap, 0, 4097, 0x5fffc000));
  CHECK_EQ_U64(s.mapped_pages, 4);
  CHECK_EQ_U64(s.map_start, 0x60000000);
  CHECK_EQ_U64(s.map_start - s.map_low, s.mapped_pages * page);
  /* Relocated MAP_FIXED pages are counted apart; honoured ones are not. */
  runtime_mem_event moved = ev(runtime_mem_mmap, 0x50000000, 8192, 0x5fffa000);
  moved.fixed = true;
  s = after(s, moved);
  runtime_mem_event honoured =
      ev(runtime_mem_mmap, 0x5fff8000, 8192, 0x5fff8000);
  honoured.fixed = true;
  s = after(s, honoured);
  CHECK_EQ_U64(s.relocated_pages, 2);
  CHECK_EQ_U64(s.map_start - s.map_low, s.mapped_pages * page);
  /* A zero page size counts no pages instead of dividing by zero. */
  runtime_mem_stats z = {};
  const runtime_mem_event one = ev(runtime_mem_mmap, 0, 4096, 0x5ffff000);
  runtime_mem_stats_observe(&z, &one, 0);
  CHECK_EQ_U64(z.mapped_pages, 0);
  CHECK_EQ_U64(z.mapped_bytes, 4096);
  CHECK_EQ_U64(z.map_start, 0x5ffff000);
}

static void test_encode_rows(void) {
  runtime_mem_stats s = {};
  CHECK(encodes_faithfully(&s));
  s = after(s, ev(runtime_mem_brk, 0x7fff0000, 0, 0x40000000));
  CHECK(encodes_faithfully(&s));
  s = after(s, ev(runtime_mem_munmap, 0x40000000, 4096, -22));
  CHECK(encodes_faithfully(&s));
  chryso_arena_status out;
  runtime_mem_stats_encode(&s, arena_base, arena_size, incarnation, &view,
                           &out);
  CHECK(out.last_refused_call == chryso_arena_call_munmap);
  CHECK_EQ_U64(out.last_refused_errno, 22);
  runtime_mem_stats saturated = {.seq = UINT64_MAX, .refused = UINT64_MAX};
  CHECK(encodes_faithfully(&saturated));
}

static bool holds(const void *items, size_t count, void *ctx) {
  (void)ctx;
  const runtime_mem_event *events = items;
  runtime_mem_stats s = {};
  runtime_mem_stats m = {};
  for (size_t i = 0; i < count; i++) {
    const runtime_mem_stats before = s;
    runtime_mem_stats_observe(&s, &events[i], page);
    model_step(&m, &events[i]);
    if (!same(&s, &m)) {
      return false;
    }
    uint64_t sum = 0;
    for (size_t c = 0; c < runtime_mem_call_count; c++) {
      sum += s.calls[c];
    }
    if (sum != s.seq || s.fixed_relocated > s.fixed ||
        s.brk_high < before.brk_high ||
        (before.map_low != 0 && s.map_low > before.map_low) ||
        !encodes_faithfully(&s)) {
      return false;
    }
  }
  return true;
}

static void test_model(void) {
  prop_rng rng = prop_seed(0x3e3a57a75);
  for (size_t r = 0; r < rounds; r++) {
    runtime_mem_event events[max_events];
    runtime_mem_event scratch[max_events];
    const size_t count = 1 + prop_below(&rng, max_events);
    for (size_t i = 0; i < count; i++) {
      events[i] = draw_event(&rng);
    }
    if (holds(events, count, nullptr)) {
      CHECK(true);
      continue;
    }
    const size_t shrunk =
        prop_shrink(events, count, sizeof events[0], scratch, holds, nullptr);
    fprintf(stderr, "model: round %zu fails with %zu events:\n", r, shrunk);
    for (size_t i = 0; i < shrunk; i++) {
      fprintf(stderr, "  call=%u fixed=%d addr=%#llx len=%llu result=%ld\n",
              (unsigned)events[i].call, events[i].fixed,
              (unsigned long long)events[i].addr,
              (unsigned long long)events[i].len, events[i].result);
    }
    CHECK(false);
    return;
  }
}

int main(void) {
  test_errno_range();
  test_brk_rows();
  test_fixed_rows();
  test_refusal_rows();
  test_enomem_sticky();
  test_invalid_call();
  test_saturation();
  test_encode_rows();
  test_page_rows();
  test_conservation();
  test_model();
  return check_finish("mem_stats");
}
