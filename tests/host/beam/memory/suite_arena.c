/*
 * Laws for the arena unit (src/pd/beam/memory/runtime_arena.h), checked
 * against a page-array model. The generated arena uses 64-byte pages so a
 * shadow of its bytes stays small: the unit takes the page size as a
 * parameter and nothing in it depends on 4096.
 *
 * - L1 model agreement: every step's result, address and page vector, and
 *   the view, equal the model's
 * - L2 error atomicity: a refusal leaves the page vector and view unchanged
 * - L3 reuse: after unmap of n pages, map of n pages returns the highest free
 *   run, the freed pages when they are the highest
 * - L4 identity: with only map and brk, the addresses are a top-down bump's
 * - L5 fixed honesty: map_fixed returns its address or fails
 * - L6 zero contract: every page handed out readable reads zero over a
 *   0xaa-poisoned shadow once the reported range is cleared, and no other
 *   readable page loses its bytes
 * - L7 conservation: runtime_arena_check holds after every step, and
 *   live + holes equals the span above map_top
 * - L8 pull-back: freeing the page at map_top raises it to the next mapped
 *   page
 * - L9 brk separation: no mapping below the break's page, no break past
 *   map_top
 * - L10 (CHRYSO_ARENA_BUMP build): map_top never rises and freed pages are
 *   never handed out again, so the L3 test is inverted there
 *
 * Commands name an anchor (the k-th mapped page, a boundary, or a random
 * page) and lengths from a boundary table, resolved against the model's
 * state, so a sequence that ddmin shortens still exercises real ranges.
 * Every result kind and the reuse, pull-back and resume paths must be
 * generated at least once.
 *
 * Planted defects, each on a copy of the tree:
 *
 * | Planted defect | Killed by |
 * |---|---|
 * | unmap clears one page fewer | reuse, pull_back, conservation (L7) |
 * | an error path sets the bitmap before refusing (map_fixed overlaps_brk) |
 * model (L1, L2) | | map ignores holes and only takes the gap | reuse (L3),
 * model | | the first map lands one page lower | identity (L4) | | map_fixed
 * relocates when its first page is mapped | erts_reserve (L5) | | map_fixed
 * read-write reports no zeroing | erts_reserve, model (L6) | | protect commits
 * every page in the range, not only PROT_NONE ones | erts_reserve (L6) | |
 * unmap does not lower the live counter | conservation (L7), model | | the
 * frontier is never raised | pull_back (L8), conservation, model | | brk may
 * reach one page past map_top | brk (L9), model |
 */
#include "runtime_arena.h"

#include "check.h"
#include "pilot.h"
#include "prop.h"
#ifdef CHRYSO_HEGEL
#include "hegel_prop.h"
#endif

#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#ifdef CHRYSO_ARENA_BUMP
static constexpr bool bump = true;
static const char suite_name[] = "arena_bump";
#elifdef CHRYSO_HEGEL
static constexpr bool bump = false;
static const char suite_name[] = "arena_hegel";
#else
static constexpr bool bump = false;
static const char suite_name[] = "arena";
#endif

static constexpr uint64_t base = 0x40000000;
static constexpr uint64_t page = 64;
/* Not a multiple of 64, so the last word has tail bits that must stay 0. */
static constexpr uint64_t pages = 200;
static constexpr size_t words = 4;
static constexpr uint64_t size = pages * page;
static constexpr uint64_t poison = 0xaa;

static uint64_t mapped_bits[words];
static uint64_t none_bits[words];
static uint8_t shadow[pages * page];

/* ---- the model ---- */

typedef enum : uint8_t { pg_free, pg_mapped, pg_none } page_state;

typedef struct {
  page_state st[pages];
  uint64_t brk;
  uint64_t top;
  uint64_t zeroed;
} model;

static model model_new(void) {
  model m = {.brk = base, .top = pages};
  return m;
}

static uint64_t model_brk_page(const model *m) {
  return (m->brk - base + page - 1) / page;
}

static bool model_free(const model *m, uint64_t first, uint64_t end) {
  for (uint64_t p = first; p < end; p++) {
    if (m->st[p] != pg_free) {
      return false;
    }
  }
  return true;
}

static void model_lowest(model *m) {
  uint64_t p = 0;
  while (p < pages && m->st[p] == pg_free) {
    p++;
  }
  m->top = p;
}

typedef struct {
  runtime_arena_result result;
  uint64_t first;
  uint64_t end;
} mrange;

static mrange model_range(uint64_t addr, uint64_t len) {
  if (len == 0) {
    return (mrange){.result = runtime_arena_zero_length};
  }
  if (addr % page != 0) {
    return (mrange){.result = runtime_arena_not_aligned};
  }
  if (addr < base || len > UINT64_MAX - (page - 1)) {
    return (mrange){.result = runtime_arena_outside};
  }
  const uint64_t bytes = (len + page - 1) / page * page;
  if (bytes > UINT64_MAX - addr || addr + bytes > base + size) {
    return (mrange){.result = runtime_arena_outside};
  }
  return (mrange){.result = runtime_arena_ok,
                  .first = (addr - base) / page,
                  .end = (addr + bytes - base) / page};
}

/* ---- commands ---- */

typedef enum : uint8_t {
  op_map,
  op_map_fixed,
  op_unmap,
  op_protect,
  op_brk,
  op_count,
} op_kind;

typedef struct {
  op_kind op;
  bool prot_none;
  uint8_t anchor; /* 0 mapped page, 1 boundary, 2 random page */
  uint8_t length; /* index into the length table, or the page count */
  uint16_t k;     /* which mapped page, boundary or page */
  int16_t offset; /* pages from the anchor */
} command;

static uint64_t boundary(const model *m, uint16_t k) {
  const uint64_t table[] = {
      base,
      base + model_brk_page(m) * page,
      base + m->top * page,
      base + (pages - 1) * page,
      base + size,
      base + 1,
      base - page,
      UINT64_MAX & ~(page - 1),
      m->brk,
  };
  return table[k % (sizeof table / sizeof table[0])];
}

static uint64_t resolve_addr(const model *m, const command *c) {
  uint64_t a = base + (c->k % pages) * page;
  const unsigned anchor = c->anchor % 3u;
  if (anchor == 1) {
    a = boundary(m, c->k);
  } else if (anchor == 0) {
    uint64_t live = 0;
    for (uint64_t p = 0; p < pages; p++) {
      live += m->st[p] != pg_free;
    }
    a = base + m->top * page;
    uint64_t want = live == 0 ? UINT64_MAX : c->k % live;
    for (uint64_t p = 0; p < pages; p++) {
      if (m->st[p] != pg_free && want-- == 0) {
        a = base + p * page;
        break;
      }
    }
  }
  /* Unsigned wrap is the intent: a negative offset steps below the anchor,
   * and an address past the top or below base is a case the laws cover. */
  return a + (uint64_t)((int64_t)c->offset * (int64_t)page);
}

static uint64_t resolve_len(const command *c) {
  const uint64_t table[] = {0,
                            1,
                            page - 1,
                            page,
                            page + 1,
                            3 * page,
                            size,
                            size + page,
                            UINT64_MAX - 10,
                            UINT64_MAX - (page - 1)};
  const size_t n = sizeof table / sizeof table[0];
  if (c->length < n) {
    return table[c->length];
  }
  /* Otherwise a page count, sometimes a partial page. */
  return (uint64_t)(c->length - n + 1) * page - (c->length % 3 == 0 ? 7 : 0);
}

[[maybe_unused]] static command draw(prop_rng *rng) {
  return (command){
      .op = (op_kind)prop_below(rng, op_count),
      .prot_none = prop_chance(rng, 25),
      .anchor = (uint8_t)prop_below(rng, 3),
      .length = (uint8_t)prop_below(rng, 10 + 32),
      .k = (uint16_t)prop_below(rng, 1024),
      .offset = (int16_t)((int)prop_below(rng, 9) - 4),
  };
}

/* ---- the run ---- */

typedef struct {
  size_t results[runtime_arena_exhausted + 1];
  size_t reuse;
  size_t pull_back;
  size_t resume;
} tally;

static bool page_readable(const runtime_arena *a, uint64_t p) {
  return runtime_arena_page_mapped(a, p) && !runtime_arena_page_none(a, p);
}

static bool page_reads(uint64_t p, uint8_t v) {
  for (uint64_t i = 0; i < page; i++) {
    if (shadow[p * page + i] != v) {
      return false;
    }
  }
  return true;
}

static void apply_zero(const runtime_arena_step *s) {
  if (s->zero_len != 0) {
    memset(&shadow[s->zero_from - base], 0, s->zero_len);
  }
}

static bool same_vector(const runtime_arena *a, const model *m) {
  for (uint64_t p = 0; p < pages; p++) {
    const page_state want = m->st[p];
    if (runtime_arena_page_mapped(a, p) != (want != pg_free) ||
        runtime_arena_page_none(a, p) != (want == pg_none)) {
      return false;
    }
  }
  return true;
}

static bool same_view(const runtime_arena *a, const model *m) {
  uint64_t live = 0;
  uint64_t none = 0;
  for (uint64_t p = 0; p < pages; p++) {
    live += m->st[p] != pg_free;
    none += m->st[p] == pg_none;
  }
  const runtime_arena_view v = runtime_arena_observe(a);
  return v.map_top == base + m->top * page && v.live_pages == live &&
         v.none_pages == none && v.zeroed_pages == m->zeroed &&
         v.live_pages + v.hole_pages == pages - m->top;
}

/* Member by member: equality never depends on padding bytes. */
static bool same_values(const runtime_arena_view *x,
                        const runtime_arena_view *y) {
  return x->map_top == y->map_top && x->live_pages == y->live_pages &&
         x->hole_pages == y->hole_pages && x->none_pages == y->none_pages &&
         x->zeroed_pages == y->zeroed_pages;
}

/* One command on both. handed[] marks the pages the model says were handed
 * out readable, which must read zero after the unit's zero ranges. */
static bool step(runtime_arena *a, model *m, const command *c, tally *t) {
  bool handed[pages] = {};
  bool readable_before[pages] = {};
  for (uint64_t p = 0; p < pages; p++) {
    readable_before[p] = page_readable(a, p);
  }
  const runtime_arena_view before = runtime_arena_observe(a);
  const uint64_t top_before = m->top;
  const uint64_t addr = resolve_addr(m, c);
  const uint64_t len = resolve_len(c);
  runtime_arena_result want = runtime_arena_ok;
  runtime_arena_result got = runtime_arena_ok;
  uint64_t want_addr = 0;
  uint64_t got_addr = 0;

  switch (c->op) {
  case op_map: {
    if (len == 0) {
      want = runtime_arena_zero_length;
    } else if (len > UINT64_MAX - (page - 1)) {
      want = runtime_arena_exhausted;
    } else {
      const uint64_t n = (len + page - 1) / page;
      const uint64_t lo = model_brk_page(m);
      bool found = false;
      uint64_t start = 0;
      if (bump) {
        if (n <= m->top - lo) {
          found = true;
          start = m->top - n;
        }
      } else if (n <= pages) {
        for (uint64_t s = pages - n + 1; s-- > lo;) {
          if (model_free(m, s, s + n)) {
            found = true;
            start = s;
            break;
          }
        }
      }
      if (!found) {
        want = runtime_arena_exhausted;
      } else {
        if (start >= m->top) {
          t->reuse++;
        }
        for (uint64_t p = start; p < start + n; p++) {
          m->st[p] = c->prot_none ? pg_none : pg_mapped;
          handed[p] = !c->prot_none;
        }
        if (!c->prot_none) {
          m->zeroed += n;
        }
        if (start < m->top) {
          m->top = start;
        }
        want_addr = base + start * page;
      }
    }
    const runtime_arena_step s = runtime_arena_map(a, len, c->prot_none);
    apply_zero(&s);
    got = s.result;
    got_addr = s.result == runtime_arena_ok ? s.addr : 0;
    break;
  }
  case op_map_fixed: {
    const mrange r = model_range(addr, len);
    want = r.result;
    if (want == runtime_arena_ok && r.first < model_brk_page(m)) {
      want = runtime_arena_overlaps_brk;
    }
    if (want == runtime_arena_ok) {
      for (uint64_t p = r.first; p < r.end; p++) {
        m->st[p] = c->prot_none ? pg_none : pg_mapped;
        handed[p] = !c->prot_none;
      }
      if (!c->prot_none) {
        m->zeroed += r.end - r.first;
      }
      if (r.first < m->top) {
        m->top = r.first;
      }
      want_addr = addr;
    }
    const runtime_arena_step s =
        runtime_arena_map_fixed(a, addr, len, c->prot_none);
    apply_zero(&s);
    got = s.result;
    got_addr = s.result == runtime_arena_ok ? s.addr : 0;
    /* L5: an accepted MAP_FIXED is answered at its own address. */
    if (got == runtime_arena_ok && got_addr != addr) {
      return false;
    }
    break;
  }
  case op_unmap: {
    const mrange r = model_range(addr, len);
    want = r.result;
    if (want == runtime_arena_ok && r.first < model_brk_page(m)) {
      want = runtime_arena_overlaps_brk;
    }
    if (want == runtime_arena_ok) {
      for (uint64_t p = r.first; p < r.end; p++) {
        m->st[p] = pg_free;
      }
      if (!bump && m->top < pages && m->st[m->top] == pg_free) {
        model_lowest(m);
        t->pull_back++;
      }
      want_addr = addr;
    }
    const runtime_arena_step s = runtime_arena_unmap(a, addr, len);
    got = s.result;
    got_addr = s.result == runtime_arena_ok ? s.addr : 0;
    break;
  }
  case op_protect: {
    mrange r = {.result = runtime_arena_ok};
    if (addr % page != 0) {
      want = runtime_arena_not_aligned;
    } else if (len != 0) {
      r = model_range(addr, len);
      want = r.result;
      if (want == runtime_arena_ok) {
        for (uint64_t p = r.first; p < r.end; p++) {
          if (m->st[p] == pg_free) {
            want = runtime_arena_not_mapped;
          }
        }
      }
    }
    if (want == runtime_arena_ok) {
      want_addr = addr;
      for (uint64_t p = r.first; p < r.end; p++) {
        if (c->prot_none) {
          m->st[p] = pg_none;
        } else if (m->st[p] == pg_none) {
          m->st[p] = pg_mapped;
          handed[p] = true;
          m->zeroed++;
        }
      }
    }
    runtime_arena_step s = runtime_arena_protect(a, addr, len, c->prot_none);
    apply_zero(&s);
    got = s.result;
    got_addr = s.result == runtime_arena_ok ? s.addr : 0;
    const uint64_t end =
        r.result == runtime_arena_ok && len != 0 ? base + r.end * page : 0;
    size_t guard = 0;
    while (s.result == runtime_arena_ok && s.resume != 0 && guard++ < pages) {
      t->resume++;
      s = runtime_arena_protect(a, s.resume, end - s.resume, c->prot_none);
      apply_zero(&s);
      if (s.result != runtime_arena_ok) {
        return false;
      }
    }
    break;
  }
  case op_brk: {
    /* Requests near the break and map_top, plus 0 (the query) and outside. */
    const uint64_t request = c->anchor % 3 == 0 ? 0 : addr + (c->k % 5);
    const uint64_t limit = base + m->top * page;
    if (request == 0) {
      /* The query: nothing changes. */
    } else if (request < base) {
      want = runtime_arena_outside;
    } else if (request > limit) {
      want = runtime_arena_exhausted;
    } else {
      m->brk = request;
    }
    want_addr = m->brk;
    const runtime_arena_step s = runtime_arena_brk(a, request);
    got = s.result;
    got_addr = s.addr;
    break;
  }
  case op_count:
    return false;
  }

  if (got > runtime_arena_exhausted) {
    return false;
  }
  t->results[got]++;
  if (got != want || got_addr != want_addr) {
    return false;
  }
  /* L2: a refusal changes nothing the observation shows. */
  if (got != runtime_arena_ok) {
    const runtime_arena_view after = runtime_arena_observe(a);
    if (!same_values(&after, &before)) {
      return false;
    }
  }
  if (!same_vector(a, m) || !same_view(a, m) ||
      runtime_arena_check(a) != runtime_arena_check_ok) {
    return false;
  }
  /* L10: the bump control never reclaims address space. */
  if (bump && m->top > top_before) {
    return false;
  }
  /* L6: handed-out pages read zero, and readable pages that stayed readable
   * and were not handed out keep the poison the client left in them. */
  for (uint64_t p = 0; p < pages; p++) {
    if (handed[p] && !page_reads(p, 0)) {
      return false;
    }
    if (!handed[p] && readable_before[p] && page_readable(a, p) &&
        !page_reads(p, poison)) {
      return false;
    }
  }
  /* The client uses what it got: dirty it again. */
  for (uint64_t p = 0; p < pages; p++) {
    if (handed[p]) {
      memset(&shadow[p * page], (int)poison, page);
    }
  }
  return true;
}

static runtime_arena fresh(void) {
  runtime_arena a = {};
  const runtime_arena_result r =
      runtime_arena_init(&a, base, size, page, mapped_bits, none_bits, words);
  CHECK(r == runtime_arena_ok);
  /* A warm boot: every byte is dirty. */
  memset(shadow, (int)poison, sizeof shadow);
  return a;
}

static tally coverage;

static bool holds(const void *items, size_t count, void *ctx) {
  tally *t = ctx;
  const command *cmds = items;
  runtime_arena a = fresh();
  model m = model_new();
  for (size_t i = 0; i < count; i++) {
    if (!step(&a, &m, &cmds[i], t)) {
      return false;
    }
  }
  return true;
}

static constexpr size_t rounds = 400;
static constexpr size_t max_cmds = 64;

static void print_commands(const command *cmds, size_t count) {
  for (size_t i = 0; i < count; i++) {
    fprintf(stderr, "  op=%u none=%d anchor=%u k=%u offset=%d length=%u\n",
            (unsigned)cmds[i].op, cmds[i].prot_none, (unsigned)cmds[i].anchor,
            (unsigned)cmds[i].k, (int)cmds[i].offset, (unsigned)cmds[i].length);
  }
}

#ifndef CHRYSO_HEGEL
static void test_model(void) {
  const uint64_t seed = pilot_seed(suite_name, bump ? 0xb0b0a7e4 : 0xa7e4a7e4);
  const struct timespec started = pilot_now();
  prop_rng rng = prop_seed(seed);
  for (size_t r = 0; r < rounds; r++) {
    command cmds[max_cmds] = {};
    command scratch[max_cmds] = {};
    const size_t count = 1 + prop_below(&rng, max_cmds);
    for (size_t i = 0; i < count; i++) {
      cmds[i] = draw(&rng);
    }
    if (holds(cmds, count, &coverage)) {
      CHECK(true);
      continue;
    }
    tally ignored = {};
    const size_t shrunk =
        prop_shrink(cmds, count, sizeof cmds[0], scratch, holds, &ignored);
    pilot_line("prop", seed, true, shrunk, pilot_elapsed_ms(&started));
    fprintf(stderr, "%s model: round %zu fails with %zu commands:\n",
            suite_name, r, shrunk);
    print_commands(cmds, shrunk);
    CHECK(false);
    return;
  }
  pilot_line("prop", seed, false, 0, pilot_elapsed_ms(&started));
}
#else
/* The same distribution as draw(), from Hegel's draws. */
static command draw_hegel(hp_case *c) {
  return (command){
      .op = (op_kind)hp_below(c, op_count),
      .prot_none = hp_chance(c, 25),
      .anchor = (uint8_t)hp_below(c, 3),
      .length = (uint8_t)hp_below(c, 10 + 32),
      .k = (uint16_t)hp_below(c, 1024),
      .offset = (int16_t)((int)hp_below(c, 9) - 4),
  };
}

typedef struct {
  size_t count;
  command cmds[max_cmds];
} last_failure;

static void model_body(hp_case *c, void *ctx) {
  last_failure *seen = ctx;
  command cmds[max_cmds] = {};
  const size_t count = 1 + (size_t)hp_below(c, max_cmds);
  for (size_t i = 0; i < count; i++) {
    /* One span per command, so the shrinker removes whole commands. */
    hp_span_begin(c, 1);
    cmds[i] = draw_hegel(c);
    hp_span_end(c);
  }
  if (hp_stopped(c) || holds(cmds, count, &coverage)) {
    return;
  }
  seen->count = count;
  memcpy(seen->cmds, cmds, count * sizeof cmds[0]);
  hp_fail(c, "the arena disagrees with its model");
}

static void test_model(void) {
  const uint64_t seed = pilot_seed(suite_name, 0xa7e4a7e4);
  const struct timespec started = pilot_now();
  last_failure seen = {};
  hp_result r = {};
  hp_run(&(hp_config){.name = suite_name, .seed = seed, .cases = rounds},
         model_body, &seen, &r);
  const bool killed = r.verdict == hp_failed;
  pilot_line("hegel", seed, killed, killed ? seen.count : 0,
             pilot_elapsed_ms(&started));
  if (killed) {
    fprintf(stderr, "%s model: fails with %zu commands:\n", suite_name,
            seen.count);
    print_commands(seen.cmds, seen.count);
  }
  CHECK_EQ_U64(r.verdict, hp_passed);
}
#endif

/* Every class the laws speak about must have been generated. */
static void test_coverage(void) {
  for (size_t i = 0; i <= runtime_arena_exhausted; i++) {
    if (coverage.results[i] == 0) {
      fprintf(stderr, "%s: result %zu never generated\n", suite_name, i);
    }
    CHECK(coverage.results[i] != 0);
  }
  CHECK(coverage.resume != 0);
  if (bump) {
    CHECK_EQ_U64(coverage.reuse, 0);
    CHECK_EQ_U64(coverage.pull_back, 0);
  } else {
    CHECK(coverage.reuse != 0);
    CHECK(coverage.pull_back != 0);
  }
}

static void test_init(void) {
  runtime_arena a = {};
  CHECK(runtime_arena_init(&a, base, size, 0, mapped_bits, none_bits, words) ==
        runtime_arena_not_aligned);
  CHECK(runtime_arena_init(&a, base, size, 48, mapped_bits, none_bits, words) ==
        runtime_arena_not_aligned);
  CHECK(runtime_arena_init(&a, base + 1, size, page, mapped_bits, none_bits,
                           words) == runtime_arena_not_aligned);
  CHECK(runtime_arena_init(&a, base, size + 1, page, mapped_bits, none_bits,
                           words) == runtime_arena_not_aligned);
  CHECK(runtime_arena_init(&a, 0, size, page, mapped_bits, none_bits, words) ==
        runtime_arena_outside);
  CHECK(runtime_arena_init(&a, UINT64_MAX & ~(page - 1), size, page,
                           mapped_bits, none_bits,
                           words) == runtime_arena_outside);
  CHECK(runtime_arena_init(&a, base, size, page, mapped_bits, none_bits,
                           words - 1) == runtime_arena_outside);
  /* A refused init leaves the state alone. */
  CHECK_EQ_U64(a.base, 0);
  CHECK(runtime_arena_init(&a, base, size, page, mapped_bits, none_bits,
                           words) == runtime_arena_ok);
  CHECK(runtime_arena_check(&a) == runtime_arena_check_ok);
  const runtime_arena_view v = runtime_arena_observe(&a);
  CHECK_EQ_U64(v.map_top, base + size);
  CHECK_EQ_U64(v.live_pages + v.hole_pages, 0);
}

/* L4: maps alone are a top-down bump allocator. */
static void test_identity(void) {
  runtime_arena a = fresh();
  uint64_t top = base + size;
  const uint64_t lens[] = {1, page, page + 1, 5 * page, 2 * page - 1};
  for (size_t i = 0; i < sizeof lens / sizeof lens[0]; i++) {
    const uint64_t bytes = (lens[i] + page - 1) / page * page;
    const runtime_arena_step s = runtime_arena_map(&a, lens[i], false);
    CHECK(s.result == runtime_arena_ok);
    top -= bytes;
    CHECK_EQ_U64(s.addr, top);
    CHECK_EQ_U64(s.zero_from, top);
    CHECK_EQ_U64(s.zero_len, bytes);
  }
}

/* L3: freed pages are handed out again, zeroed. The bump control inverts it. */
static void test_reuse(void) {
  runtime_arena a = fresh();
  const runtime_arena_step x = runtime_arena_map(&a, 4 * page, false);
  const runtime_arena_step y = runtime_arena_map(&a, 4 * page, false);
  CHECK(runtime_arena_unmap(&a, x.addr, 4 * page).result == runtime_arena_ok);
  const runtime_arena_step z = runtime_arena_map(&a, 4 * page, false);
  CHECK(z.result == runtime_arena_ok);
  if (bump) {
    CHECK(z.addr == y.addr - 4 * page);
  } else {
    CHECK_EQ_U64(z.addr, x.addr);
    CHECK_EQ_U64(z.zero_len, 4 * page);
  }
}

/* L8: freeing the lowest mapping lets the gap grow back. */
static void test_pull_back(void) {
  runtime_arena a = fresh();
  const runtime_arena_step x = runtime_arena_map(&a, 2 * page, false);
  const runtime_arena_step y = runtime_arena_map(&a, 3 * page, false);
  const runtime_arena_step z = runtime_arena_map(&a, 1 * page, false);
  CHECK(runtime_arena_unmap(&a, y.addr, 3 * page).result == runtime_arena_ok);
  CHECK_EQ_U64(runtime_arena_observe(&a).map_top, z.addr);
  CHECK(runtime_arena_unmap(&a, z.addr, page).result == runtime_arena_ok);
  const runtime_arena_view v = runtime_arena_observe(&a);
  CHECK_EQ_U64(v.map_top, bump ? z.addr : x.addr);
  CHECK(runtime_arena_check(&a) == runtime_arena_check_ok);
}

/* ERTS's literal carrier: reserve PROT_NONE, commit and unreserve inside it
 * with MAP_FIXED. Reservations and unreserves zero nothing. */
static void test_erts_reserve(void) {
  runtime_arena a = fresh();
  const runtime_arena_step r = runtime_arena_map(&a, 16 * page, true);
  CHECK(r.result == runtime_arena_ok);
  CHECK_EQ_U64(r.zero_len, 0);
  const runtime_arena_step c =
      runtime_arena_map_fixed(&a, r.addr + 4 * page, 4 * page, false);
  CHECK(c.result == runtime_arena_ok);
  CHECK_EQ_U64(c.addr, r.addr + 4 * page);
  CHECK_EQ_U64(c.zero_from, r.addr + 4 * page);
  CHECK_EQ_U64(c.zero_len, 4 * page);
  CHECK_EQ_U64(runtime_arena_observe(&a).none_pages, 12);
  const runtime_arena_step u =
      runtime_arena_map_fixed(&a, r.addr + 4 * page, 4 * page, true);
  CHECK(u.result == runtime_arena_ok);
  CHECK_EQ_U64(u.zero_len, 0);
  CHECK_EQ_U64(runtime_arena_observe(&a).none_pages, 16);
  CHECK_EQ_U64(runtime_arena_observe(&a).live_pages, 16);
  /* mprotect commits only the PROT_NONE runs, one run per call. */
  CHECK(runtime_arena_protect(&a, r.addr, 2 * page, false).zero_len ==
        2 * page);
  const runtime_arena_step p =
      runtime_arena_protect(&a, r.addr, 4 * page, false);
  CHECK_EQ_U64(p.zero_from, r.addr + 2 * page);
  CHECK_EQ_U64(p.zero_len, 2 * page);
  CHECK_EQ_U64(p.resume, 0);
}

/* L9 and the Linux brk shape. */
static void test_brk(void) {
  runtime_arena a = fresh();
  CHECK_EQ_U64(runtime_arena_brk(&a, 0).addr, base);
  const runtime_arena_step m = runtime_arena_map(&a, 8 * page, false);
  const runtime_arena_step over = runtime_arena_brk(&a, m.addr + 1);
  CHECK(over.result == runtime_arena_exhausted);
  CHECK_EQ_U64(over.addr, base);
  const runtime_arena_step up = runtime_arena_brk(&a, m.addr);
  CHECK(up.result == runtime_arena_ok);
  CHECK_EQ_U64(up.addr, m.addr);
  /* The break's page is now taken: nothing maps there or below. */
  CHECK(runtime_arena_map_fixed(&a, m.addr - page, page, false).result ==
        runtime_arena_overlaps_brk);
  CHECK(runtime_arena_map(&a, page, false).result == runtime_arena_exhausted);
  CHECK(runtime_arena_brk(&a, base - 1).result == runtime_arena_outside);
}

static void test_lengths(void) {
  runtime_arena a = fresh();
  CHECK(runtime_arena_map(&a, 0, false).result == runtime_arena_zero_length);
  CHECK(runtime_arena_map(&a, UINT64_MAX, false).result ==
        runtime_arena_exhausted);
  CHECK(runtime_arena_map(&a, size + 1, false).result ==
        runtime_arena_exhausted);
  CHECK(runtime_arena_unmap(&a, base + size - page, UINT64_MAX).result ==
        runtime_arena_outside);
  CHECK(runtime_arena_unmap(&a, base + size - page, 2 * page).result ==
        runtime_arena_outside);
  CHECK(runtime_arena_unmap(&a, base + 3, page).result ==
        runtime_arena_not_aligned);
  /* A free of pages never mapped is accepted and counted. */
  CHECK(runtime_arena_unmap(&a, base + size - page, page).result ==
        runtime_arena_ok);
  CHECK_EQ_U64(a.unmapped_unknown, 1);
  CHECK(runtime_arena_protect(&a, base + size - page, page, false).result ==
        runtime_arena_not_mapped);
  CHECK(runtime_arena_protect(&a, base + size - page, 0, false).result ==
        runtime_arena_ok);
}

int main(void) {
  test_init();
  test_identity();
  test_reuse();
  test_pull_back();
  test_erts_reserve();
  test_brk();
  test_lengths();
  test_model();
  test_coverage();
  return check_finish(suite_name);
}
